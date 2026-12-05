#if (LEVERAGE_MANAGED_CANDIDATE || LEVERAGE_PUBLIC_RELEASE) && os(macOS)
import Darwin
import Foundation
import LeverageKit

#if LEVERAGE_NATIVE_CANDIDATE
/// How the native candidate asks the owner about a Docker beta workspace.
public struct BetaImportPrompts: Sendable {
    /// The Docker beta's standard support folder.
    public let legacySupport: URL
    public let home: URL
    /// Where `docker` is looked for; the app's standard folders unless a test names others.
    public let dockerFolders: [URL]
    /// Returns the chosen beta folder, or nil for a new workspace.
    public let choose: @MainActor @Sendable (URL) throws -> URL?
    /// True to resume an unfinished import, false to reopen the beta.
    public let resume: @MainActor @Sendable () throws -> Bool
    /// Shows why the import stopped (for example, Docker is not running).
    public let report: @MainActor @Sendable (String) -> Void

    public init(legacySupport: URL, home: URL, choose: @escaping @MainActor @Sendable (URL) throws -> URL?,
                resume: @escaping @MainActor @Sendable () throws -> Bool, report: @escaping @MainActor @Sendable (String) -> Void,
                dockerFolders: [URL]? = nil) {
        self.legacySupport = legacySupport
        self.home = home
        self.dockerFolders = dockerFolders ?? DockerLocator.applicationFolders(home: home)
        self.choose = choose
        self.resume = resume
        self.report = report
    }
}
#endif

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
    #if LEVERAGE_NATIVE_CANDIDATE
    private let betaImport: BetaImportPrompts?
    #endif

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
        #if LEVERAGE_NATIVE_CANDIDATE
        betaImport = nil
        #endif
    }

    #if LEVERAGE_NATIVE_CANDIDATE
    /// The native runtime's workspace. Before a new one starts, offers to
    /// import a Docker beta workspace.
    public init(support: URL, executable: URL, buildID: String, log: Log, betaImport: BetaImportPrompts) {
        workspaceDirectoryName = "native"
        bindsWorkspaceToBuild = false
        self.support = support
        self.executable = executable
        self.buildID = buildID
        self.log = log
        self.betaImport = betaImport
    }
    #endif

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
            #if LEVERAGE_NATIVE_CANDIDATE
            let migration = try await chooseImport(disk: disk)
            #endif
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
            #if LEVERAGE_NATIVE_CANDIDATE
            if let migration, let betaImport {
                try await migration.complete(buildID: buildID, docker: Self.docker(betaImport),
                                             home: betaImport.home, runtimeRunning: { vm.isRunning })
            }
            #endif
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
            #if LEVERAGE_NATIVE_CANDIDATE
            if let betaImport, !(error is CancellationError), (error as? CocoaError)?.code != .userCancelled {
                let reason: String? = switch error {
                case let failure as ImportFailure: failure.localizedDescription
                case AppLockError.heldByAnotherCopy: "Quit the beta Leverage app, then try again to import its workspace."
                default: nil
                }
                if let reason { await betaImport.report(reason) }
            }
            #endif
            return current
        }
    }

    #if LEVERAGE_NATIVE_CANDIDATE
    private static func docker(_ prompts: BetaImportPrompts) -> URL? {
        DockerLocator(folders: prompts.dockerFolders).locate()
    }

    /// Before a new native workspace starts, the owner may choose the Docker
    /// beta's workspace. An unfinished import resumes, or reopens the beta
    /// as it was. Returns the import the runtime must finish on this start.
    private func chooseImport(disk: URL) async throws -> InstalledBetaImport? {
        guard let betaImport else { return nil }
        try InstalledBetaImport.finishParking(support: support, workspace: disk)
        let compose = betaImport.legacySupport.appendingPathComponent("server/compose.yaml")
        guard let migration = try InstalledBetaImport.existing(support: support) else {
            guard !FileManager.default.fileExists(atPath: disk.path), InstalledBetaImport.regular(compose),
                  let source = try await betaImport.choose(betaImport.legacySupport) else { return nil }
            return try InstalledBetaImport.select(source: source, support: support, workspace: disk)
        }
        if !InstalledBetaImport.regular(migration.enabledProof), try await !betaImport.resume() {
            try migration.cancelBeforeWrites(docker: Self.docker(betaImport), home: betaImport.home,
                                             support: support, workspace: disk)
            throw ImportFailure("The beta workspace is ready to reopen. Open the beta app to use it. The unfinished import was kept in this Mac's support folder.")
        }
        if !InstalledBetaImport.regular(migration.enabledProof) { try migration.prepareForRuntimeStart() }
        return migration
    }
    #endif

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
