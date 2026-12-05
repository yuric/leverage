#if (LEVERAGE_MANAGED_CANDIDATE || LEVERAGE_PUBLIC_RELEASE) && os(macOS)
import Darwin
import Foundation
import LeverageKit

/// Owns the workspace process for the lifetime of the app: the managed
/// candidate's VM, or the public build's signed native runtime. Only a
/// successful boot publishes the endpoint. Each start has its own control
/// directory.
public actor ManagedGuestServer: ServerSupervising {
    private let support: URL
    private let executable: URL
    private let workspaceDirectoryName: String
    private let bindsWorkspaceToBuild: Bool
    private let buildID: String
    private let log: Log
    private var boot: (process: Process, control: URL)?
    private var current: ServerState = .notStarted
    private var starting: Task<ServerState, Never>?
    private var stopping: Task<Void, Never>?

    /// The workspace lives in `support/<workspaceDirectoryName>`. When
    /// `bindsWorkspaceToBuild`, the first build to create it records itself
    /// in `<workspaceDirectoryName>-build` and no other build may open it.
    /// The public build's signed native runtime keeps its own build record and
    /// lets a newer build open the workspace only after a verified backup.
    public init(support: URL, executable: URL, buildID: String, log: Log,
                workspaceDirectoryName: String = "guest", bindsWorkspaceToBuild: Bool = true) {
        self.workspaceDirectoryName = workspaceDirectoryName
        self.bindsWorkspaceToBuild = bindsWorkspaceToBuild
        self.support = support
        self.executable = executable
        self.buildID = buildID
        self.log = log
    }

    public func state() async -> ServerState {
        if case .running = current, boot?.process.isRunning != true {
            current = .failed(reason: "The workspace stopped.")
        }
        return current
    }

    public func start() async -> ServerState {
        if let stopping { await stopping.value }
        if let starting { return await starting.value }
        if case .running = await state() { return current }
        let pending = Task { await launch() }
        starting = pending
        let state = await pending.value
        starting = nil
        return state
    }

    private func launch() async -> ServerState {
        if boot?.process.isRunning == false { await stopGuest() }
        current = .starting
        do {
            try Task.checkCancellation()
            let fm = FileManager.default
            let disk = support.appendingPathComponent(workspaceDirectoryName, isDirectory: true)
            let control = support.appendingPathComponent("boot-" + UUID().uuidString, isDirectory: true)
            let permit = support.appendingPathComponent("server/release-status", isDirectory: true)
            let reopen = fm.fileExists(atPath: disk.path)
            // The native runtime checks its own build record instead.
            if bindsWorkspaceToBuild {
                let marker = support.appendingPathComponent(workspaceDirectoryName + "-build")
                if fm.fileExists(atPath: marker.path) {
                    guard try String(contentsOf: marker, encoding: .utf8) == buildID else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                } else {
                    guard !reopen else { throw CocoaError(.fileReadCorruptFile) }
                    try Data(buildID.utf8).write(to: marker, options: .withoutOverwriting)
                }
            }
            guard mkdir(control.path, 0o700) == 0 else { throw POSIXError(.EIO) }
            let vm = Process()
            vm.executableURL = executable
            vm.arguments = [disk.path, permit.path, String(WorkspacePort.range.lowerBound),
                            String(WorkspacePort.range.upperBound), control.path, reopen ? "reopen" : "seed"]
            vm.environment = ["PATH": "/usr/bin:/bin"]
            try vm.run()
            boot = (vm, control)
            for _ in 0..<450 {
                try Task.checkCancellation()
                guard vm.isRunning else { throw POSIXError(.ESRCH) }
                if let text = try? String(contentsOf: control.appendingPathComponent("endpoint"), encoding: .utf8) {
                    guard let url = HostedEndpoints.localAPI(environment: [EnvironmentKeys.apiURL: text.trimmingCharacters(in: .newlines)], publicRelease: true),
                          await ServerSupervisor.apiAnswersHealth(url), vm.isRunning else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    try Task.checkCancellation()
                    current = .running(apiBaseURL: url)
                    return current
                }
                try await Task.sleep(for: .seconds(1))
            }
            throw POSIXError(.ETIMEDOUT)
        } catch {
            log.error("The managed workspace could not start: \(error)")
            await stopGuest()
            current = .failed(reason: "The workspace could not start.")
            return current
        }
    }

    public func pauseForRelease() async {
        if let stopping { await stopping.value; return }
        let pending = starting
        pending?.cancel()
        let shutdown = Task {
            _ = await pending?.value
            await stopGuest()
            current = .notStarted
        }
        stopping = shutdown
        await shutdown.value
        stopping = nil
    }

    private func stopGuest() async {
        guard let boot else { return }
        self.boot = nil
        do { try Data().write(to: boot.control.appendingPathComponent("finish")) }
        catch { log.error("Could not request a workspace shutdown: \(error)") }
        // Startup itself can be cancelled. Let the independent shutdown wait
        // even then, so that PostgreSQL can finish writing before the VM ends.
        await Task {
            for _ in 0..<120 where boot.process.isRunning { try? await Task.sleep(for: .seconds(1)) }
            if boot.process.isRunning { boot.process.terminate() }
            boot.process.waitUntilExit()
        }.value
        try? FileManager.default.removeItem(at: boot.control)
    }
}
#endif
