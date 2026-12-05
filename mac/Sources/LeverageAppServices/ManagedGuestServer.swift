#if (LEVERAGE_MANAGED_CANDIDATE || LEVERAGE_PUBLIC_RELEASE) && os(macOS)
import Darwin
import Foundation
import LeverageKit

#if LEVERAGE_PUBLIC_RELEASE
/// The owner's choice for an unfinished import of the Docker beta.
public enum BetaImportResume: Sendable {
    /// Go on moving the beta's workspace.
    case finish
    /// Leave the beta as it was and open this Mac's workspace now; the beta is not offered again.
    case startNew
    /// Leave the beta as it was, for the beta app to open.
    case reopenBeta
}

/// How the public app asks the owner about a Docker beta workspace.
public struct BetaImportPrompts: Sendable {
    public let home: URL
    /// Where `docker` is looked for; the app's standard folders unless a test names others.
    public let dockerFolders: [URL]
    /// True to move the beta workspace in this support folder, false for a new
    /// workspace, nil (Cancel) to decide later.
    public let choose: @MainActor @Sendable () -> Bool?
    /// What to do with an unfinished import, or nil (Cancel) to decide later.
    public let resume: @MainActor @Sendable () -> BetaImportResume?
    /// Shows why the import stopped (for example, Docker is not running).
    public let report: @MainActor @Sendable (String) -> Void

    public init(home: URL, choose: @escaping @MainActor @Sendable () -> Bool?,
                resume: @escaping @MainActor @Sendable () -> BetaImportResume?, report: @escaping @MainActor @Sendable (String) -> Void,
                dockerFolders: [URL]? = nil) {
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
    #if LEVERAGE_PUBLIC_RELEASE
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
        #if LEVERAGE_PUBLIC_RELEASE
        betaImport = nil
        #endif
    }

    #if LEVERAGE_PUBLIC_RELEASE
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

    /// The folder of the release record that the app's release gate writes
    /// and the workspace's API reads. The public build shares its support
    /// folder with the Docker beta, whose API reads `server/release-status`
    /// and refuses every request under another build's record, so it keeps
    /// its own and never writes there.
    public static func releaseRecordFolder(support: URL) -> URL {
        #if LEVERAGE_PUBLIC_RELEASE
        support.appendingPathComponent("native-release-status", isDirectory: true)
        #else
        support.appendingPathComponent("server/release-status", isDirectory: true)
        #endif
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
            let permit = Self.releaseRecordFolder(support: support)
            #if LEVERAGE_PUBLIC_RELEASE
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
            // A killed app leaves its start's control folder behind. Under the
            // app's lock no other start can be using one.
            for name in (try? fm.contentsOfDirectory(atPath: support.path)) ?? []
            where name.hasPrefix("boot-") && UUID(uuidString: String(name.dropFirst(5))) != nil {
                try? fm.removeItem(at: support.appendingPathComponent(name, isDirectory: true))
            }
            guard mkdir(control.path, 0o700) == 0 else { throw POSIXError(.EIO) }
            let vm = Process()
            vm.executableURL = executable
            vm.arguments = [disk.path, permit.path, String(WorkspacePort.range.lowerBound),
                            String(WorkspacePort.range.upperBound), control.path, reopen ? "reopen" : "seed"]
            vm.environment = ["PATH": "/usr/bin:/bin"]
            try vm.run()
            boot = (vm, control)
            #if LEVERAGE_PUBLIC_RELEASE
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
            #if LEVERAGE_PUBLIC_RELEASE
            // The import's own reason, such as Docker not running; quitting has none.
            if let betaImport, let reason = (error as? ImportFailure)?.errorDescription { await betaImport.report(reason) }
            #endif
            return current
        }
    }

    #if LEVERAGE_PUBLIC_RELEASE
    private static func docker(_ prompts: BetaImportPrompts) -> URL? {
        DockerLocator(folders: prompts.dockerFolders).locate()
    }

    /// Before a new native workspace starts, the owner may choose the Docker
    /// beta's workspace. An unfinished import resumes, or leaves the beta as
    /// it was: to reopen it, or to open this Mac's workspace in this same
    /// start, which needs no Docker unless the beta's settings were parked.
    /// Returns the import the runtime must finish on this start.
    private func chooseImport(disk: URL) async throws -> InstalledBetaImport? {
        guard let betaImport else { return nil }
        try InstalledBetaImport.finishParking(support: support, workspace: disk)
        let undecided = "Nothing was changed. Choose Try again when you are ready to decide."
        guard let migration = try InstalledBetaImport.existing(support: support) else {
            guard InstalledBetaImport.offerable(support: support, workspace: disk) else { return nil }
            guard let move = await betaImport.choose() else { throw ImportFailure(undecided) }
            guard move else {
                try InstalledBetaImport.decline(support: support)
                return nil
            }
            return try InstalledBetaImport.select(support: support)
        }
        guard !InstalledBetaImport.regular(migration.enabledProof) else { return migration }
        func leaveBeta() throws {
            try migration.cancelBeforeWrites(docker: Self.docker(betaImport), home: betaImport.home, support: support, workspace: disk)
        }
        // The runtime refused to import over a workspace with data before
        // anything was exported; the record is parked without asking.
        if InstalledBetaImport.regular(disk.appendingPathComponent(InstalledBetaImport.populatedMarker)),
           !InstalledBetaImport.regular(migration.input.appendingPathComponent("fenced.json")) {
            try leaveBeta()
            return nil
        }
        switch await betaImport.resume() {
        case .finish:
            try migration.prepareForRuntimeStart()
            return migration
        case .startNew:
            try leaveBeta()
            try InstalledBetaImport.decline(support: support)
            return nil
        case .reopenBeta:
            try leaveBeta()
            throw ImportFailure("The beta workspace is ready to reopen. Open the beta app to use it. The unfinished import was kept in this Mac's support folder.")
        case nil:
            throw ImportFailure(undecided)
        }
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
            await Self.ended(boot.process)
        }.value
        try? FileManager.default.removeItem(at: boot.control)
    }

    /// Returns once the process has ended. Not waitUntilExit(): a task can
    /// resume on another thread than the one that started the process, and
    /// there waitUntilExit() can wait for good after the process ended.
    static func ended(_ process: Process) async {
        while process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
    }
}
#endif
