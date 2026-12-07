import Foundation
import LeverageKit

/// Starts the helper and keeps it running while the app is open (plan
/// PK-4, PK-8). It sends `issue_helper_token`, starts `LeverageHelper` as a
/// child process with the API address in its environment and the token as
/// the first line of its standard input, and keeps the token nowhere else:
/// not in its environment, which any process of the same user can read,
/// not in a file, not in the Keychain, never in a log or an argument. When
/// the helper exits on its own (code 3 when its token ended), a new token
/// is issued with a new key and the helper is started again, at most three
/// times in a minute; after that it stops trying until `tryAgain()`.
/// `stop()` asks the helper to stop and waits for it; a start meanwhile
/// waits for it too, so two helpers never run at once and none is lost
/// track of.
///
/// Credential messages go to the current helper's standard input, after
/// the token. The helper's standard output and standard error go to
/// `<support folder>/logs/helper.log`, which is replaced by a new file at a
/// start once it has passed 5 MB (the old one is kept as `helper.log.1`).
public actor HelperSupervisor: HelperSupervising {
    public struct Configuration: Sendable {
        /// `Contents/MacOS/LeverageHelper` in the app bundle.
        public var helperProgram: URL
        public var supportFolder: URL
        /// The app's own environment: the helper gets only the names of
        /// `passedNames` from it.
        public var environment: [String: String]
        /// The `name` `issue_helper_token` requires.
        public var helperName = "This Mac"
        public var restartLimit = 3
        public var restartWindow: TimeInterval = 60
        /// The pause before a start after a failed one.
        public var restartDelay: Duration = .seconds(1)
        /// How long the helper is given to stop before it is forced: longer
        /// than the helper gives its runners plus a runner's give-back.
        public var stopGracePeriod: Duration = StopTimings.helperStopGrace
        public var logLimitBytes = 5_000_000
        /// Reads the Mac's hosted session for each helper this supervisor
        /// launches, which gets it on its standard input at its start
        /// (FR-188): the helper never reads the Keychain item and finds
        /// nothing of the session in its environment. Nil where there is
        /// no hosted session.
        public var hostedSession: (@Sendable () -> String?)?

        public init(helperProgram: URL, supportFolder: URL, environment: [String: String]) {
            self.helperProgram = helperProgram
            self.supportFolder = supportFolder
            self.environment = environment
        }

        /// What the helper may be given from the app's environment: what a
        /// provider's tool needs from it (ProviderCatalog builds each tool's
        /// own environment from the helper's), the paths to stand-ins, and
        /// the switch to an in-memory token store for tests.
        public static let passedNames = [
            EnvironmentKeys.home, EnvironmentKeys.path, EnvironmentKeys.tmpdir, EnvironmentKeys.lang,
            EnvironmentKeys.user, EnvironmentKeys.toolDir, EnvironmentKeys.runnerPath, EnvironmentKeys.tokenStore,
            EnvironmentKeys.hostingURL, EnvironmentKeys.dockerPath,
        ]
    }

    private let removals: PendingCredentialRemovals
    private let configuration: Configuration
    private let now: @Sendable () -> Date
    private let log: Log

    private var current: HelperState = .notStarted
    private var apiBaseURL: URL?
    private var issuer: (any HelperTokenIssuing)?
    private var child: RunningSubprocess?
    /// Helpers asked to stop that have not ended yet.
    private var ending: [RunningSubprocess] = []
    /// Changes whenever a child is replaced or stopped, so that the end of
    /// an old child is not taken for the end of the current one.
    private var generation = 0
    private var restarts: [Date] = []
    private var stopping = false
    /// Changes at every `start` and `stop`: a launch that was waiting for
    /// its token when the owner stopped (and perhaps started again) gives
    /// up instead of starting a second helper.
    private var epoch = 0
    /// Runs once a launch's start returns, before the helper is taken on: a
    /// test lands a stop there.
    private let afterStart: @Sendable () async -> Void

    public init(
        configuration: Configuration,
        now: @escaping @Sendable () -> Date = { Date() },
        log: Log = Log(component: "app")
    ) {
        self.init(configuration: configuration, now: now, log: log, afterStart: {})
    }

    init(
        configuration: Configuration,
        now: @escaping @Sendable () -> Date = { Date() },
        log: Log = Log(component: "app"),
        afterStart: @escaping @Sendable () async -> Void
    ) {
        removals = PendingCredentialRemovals(supportFolder: configuration.supportFolder)
        self.configuration = configuration
        self.now = now
        self.log = log
        self.afterStart = afterStart
    }

    public func state() async -> HelperState { current }

    public func send(_ message: LocalHelperMessage) async throws {
        if case .forget(let id) = message {
            do {
                try removals.insert(id)
            } catch {
                log.warning("could not record a pending credential removal")
            }
        }
        guard let child else { throw HelperSendError.notRunning }
        try await write(message, to: child)
    }

    private func write(_ message: LocalHelperMessage, to child: RunningSubprocess) async throws {
        let line = try message.encodeLine()
        // Cancelling a session write stops its child. The write to this
        // shared helper must survive cancellation of the caller.
        do {
            try await Task { try await child.writeLine(line) }.value
        } catch {
            // The child can close its input before the supervisor sees it exit.
            throw HelperSendError.notRunning
        }
    }

    public func start(apiBaseURL: URL, issuer: any HelperTokenIssuing) async -> HelperState {
        switch current {
        case .starting, .running, .restarting: return current
        case .notStarted, .stoppedTrying, .stopped: break
        }
        self.apiBaseURL = apiBaseURL
        self.issuer = issuer
        stopping = false
        restarts = []
        epoch += 1
        let mineEpoch = epoch
        current = .starting
        // A helper an earlier stop asked to stop ends first: two never run
        // at once.
        await endingHelpersEnded()
        guard !stopping, epoch == mineEpoch else { return current }
        return await launch(restart: nil)
    }

    public func tryAgain() async -> HelperState {
        guard current == .stoppedTrying, let apiBaseURL, let issuer else { return current }
        return await start(apiBaseURL: apiBaseURL, issuer: issuer)
    }

    /// Returns once no helper this supervisor started runs: one an earlier
    /// stop is still waiting for included, so a quit that follows a Sign
    /// out does not leave before the helper has ended.
    public func stop() async {
        stopping = true
        epoch += 1
        generation += 1
        // Set before the wait: a start meanwhile waits for this helper to
        // end and then starts a new one, and owns the state from then on.
        current = .stopped
        if let running = child {
            child = nil
            ending.append(running)
            running.stop()
        }
        await endingHelpersEnded()
    }

    /// Waits for every helper asked to stop, by this call's stop or an
    /// earlier one, to end.
    private func endingHelpersEnded() async {
        while let next = ending.first {
            _ = await next.wait()
            if ending.contains(where: { $0 === next }) {
                ending.removeAll { $0 === next }
                log.info("the helper stopped")
            }
        }
    }

    // MARK: - Starting

    private func launch(restart attempt: Int?) async -> HelperState {
        current = attempt.map { .restarting(attempt: $0) } ?? .starting
        guard let apiBaseURL, let issuer else { return current }
        let mineEpoch = epoch
        // No token is issued for a helper that cannot run; trying again
        // would not help either.
        guard DockerLocator.fileIsExecutable(configuration.helperProgram.path) else {
            log.error("no helper program at \(configuration.helperProgram.path)")
            current = .stoppedTrying
            return current
        }

        guard let token = await issueToken(issuer) else { return await restartOrGiveUp() }
        // The owner may have quit, or quit and started again, while the
        // token was being issued.
        guard !stopping, epoch == mineEpoch else { return current }

        let started: RunningSubprocess
        do {
            // The token is the first line, written before any other
            // message can be. Its encoded copy goes to the start, which
            // zeroes it once written.
            let line = try LocalHelperMessage.helperToken(token: token).encodeLine()
            started = try await Subprocess.startSession(request(apiBaseURL: apiBaseURL), firstLine: consume line)
        } catch {
            await afterStart()
            // The owner may have stopped, or stopped and started again,
            // while the start was under way.
            guard !stopping, epoch == mineEpoch else { return current }
            log.error("the helper could not be started: \(error)")
            return await restartOrGiveUp()
        }
        await afterStart()
        guard !stopping, epoch == mineEpoch else {
            // A stop came while it was being started: it is ended like any
            // stopped helper, and a later start waits for it.
            ending.append(started)
            started.stop()
            return current
        }
        generation += 1
        let mine = generation
        child = started
        current = .running
        log.info("the helper started (process \(started.processID))")
        Task { [weak self] in
            let result = await started.wait()
            await self?.ended(result, generation: mine)
        }
        // The hosted session first, so it is there before the helper's
        // first Hosted apps request can need it (FR-188).
        if let token = configuration.hostedSession?(), !token.isEmpty {
            do {
                try await write(.hostedSession(token: token), to: started)
            } catch {
                log.warning("could not give the helper the hosted session")
            }
        }
        do {
            for id in try removals.pending() {
                guard generation == mine else { break }
                try await write(.forget(credentialID: id), to: started)
            }
        } catch {
            log.warning("could not send pending credential removals")
        }
        return current
    }

    /// The token of a first answer. A repeated answer carries none, so the
    /// token is issued once more with a new key; a failure gives nil.
    private func issueToken(_ issuer: any HelperTokenIssuing) async -> String? {
        for _ in 0..<2 {
            do {
                if let token = try await issuer.issueHelperToken(
                    name: configuration.helperName, idempotencyKey: IdempotencyKey().value) {
                    return token
                }
                log.warning("issue_helper_token answered a repeat with no token; issuing again with a new key")
            } catch {
                log.error("issue_helper_token failed: \(error)")
                return nil
            }
        }
        return nil
    }

    private func ended(_ result: SubprocessResult, generation ended: Int) async {
        guard ended == generation, !stopping else { return }
        child = nil
        switch result.termination {
        case .exited(3): log.warning("the helper's token ended (exit 3)")
        case .exited(let code): log.warning("the helper exited by itself (exit \(code))")
        case .signaled(let signal): log.warning("the helper ended on signal \(signal)")
        }
        _ = await restartOrGiveUp()
    }

    /// Starts the helper again unless it was started again three times in
    /// the last minute already.
    private func restartOrGiveUp() async -> HelperState {
        guard !stopping else { return current }
        let time = now()
        restarts.removeAll { time.timeIntervalSince($0) >= configuration.restartWindow }
        guard restarts.count < configuration.restartLimit else {
            log.error("the helper failed \(restarts.count + 1) times within a minute; not starting it again")
            current = .stoppedTrying
            return current
        }
        restarts.append(time)
        let attempt = restarts.count
        let mineEpoch = epoch
        current = .restarting(attempt: attempt)
        if configuration.restartDelay > .zero {
            try? await Task.sleep(for: configuration.restartDelay)
        }
        guard !stopping, epoch == mineEpoch, current == .restarting(attempt: attempt) else { return current }
        return await launch(restart: attempt)
    }

    // MARK: - The child

    private var logsFolder: URL { configuration.supportFolder.appendingPathComponent("logs", isDirectory: true) }

    /// The helper runs through `/bin/sh`, which sends its two outputs to
    /// the log file and then replaces itself with the helper (`exec`), so
    /// the process is the helper's own and its parent is the app. Its
    /// standard input remains the session's channel, whose first line is
    /// the helper's token; the request holds no token.
    private func request(apiBaseURL: URL) -> SubprocessRequest {
        let logFile = prepareLog()
        let setting = [
            EnvironmentKeys.apiURL: apiBaseURL.absoluteString,
            EnvironmentKeys.supportDir: configuration.supportFolder.path,
        ]
        let environment = Subprocess.environment(
            allowing: Configuration.passedNames, from: configuration.environment, setting: setting)
        return SubprocessRequest(
            executable: "/bin/sh",
            arguments: ["-c", "exec \"$0\" >>\"$1\" 2>&1", configuration.helperProgram.path, logFile.path],
            environment: environment,
            workingDirectory: configuration.supportFolder.path,
            gracePeriod: configuration.stopGracePeriod)
    }

    /// Makes the logs folder and replaces a log past its limit.
    private func prepareLog() -> URL {
        let manager = FileManager.default
        try? manager.createDirectory(
            at: logsFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = logsFolder.appendingPathComponent("helper.log")
        let size = (try? manager.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
        if size > configuration.logLimitBytes {
            let old = logsFolder.appendingPathComponent("helper.log.1")
            try? manager.removeItem(at: old)
            try? manager.moveItem(at: file, to: old)
        }
        if !manager.fileExists(atPath: file.path) {
            manager.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        return file
    }
}
