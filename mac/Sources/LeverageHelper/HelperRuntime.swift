import Foundation
import LeverageKit

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The helper put together: the request loop, and the parts each kind of
/// request goes to. `run()` ends on `401` (exit code 3, after stopping the
/// runs) or after `shutdown()` (exit code 0).
final class HelperRuntime: Sendable {
    let api: any HelperAPI
    let settings: HelperSettings
    let timings: HelperTimings
    let log: Log
    let launcher: Launcher
    let checks: AddChecks
    let usageRead: UsageRead
    let installer: ToolInstaller
    let cleanup: CredentialCleanup
    let hostedApps: HostedApps
    /// The hosted session the app sends on the local channel; none until
    /// it does (FR-188).
    let hostedSession: PipedHostedSession
    private let loopTask = LoopTask()

    init(
        api: any HelperAPI, settings: HelperSettings, timings: HelperTimings, log: Log,
        prober: (any TestPrompting)? = nil, fetch: ToolInstaller.Fetch? = nil,
        pending: PendingTokens = PendingTokens(),
        pendingSignInCodes: PendingSignInCodes = PendingSignInCodes(),
        vault: any TokenVault = MemoryTokenVault(),
        http: ProviderHTTP = ProviderHTTP(), usageReaders: @escaping UsageReaders.Lookup = UsageReaders.reader(for:),
        testedVersions: @escaping @Sendable (Provider) -> [String] = { $0.testedToolVersions },
        hosting: (any HostingAPI)?? = nil, hostedTimings: HostedTimings = .standard,
        maxConcurrentUsageReads: Int = UsageRead.defaultMaxConcurrentReads
    ) {
        self.api = api
        self.settings = settings
        self.timings = timings
        self.log = log
        launcher = Launcher(api: api, settings: settings, timings: timings, log: log, vault: vault)
        let prober = prober ?? RunnerProbe(timings: timings)
        cleanup = CredentialCleanup(
            folders: AccountFolders(supportFolder: settings.supportFolder), pending: pending,
            pendingSignInCodes: pendingSignInCodes, vault: vault, requests: RunningRequests(), log: log)
        checks = AddChecks(
            api: api, settings: settings, timings: timings, prober: prober, log: log, cleanup: cleanup,
            tokens: TokenChecks(pending: pending, vault: vault, http: http, timeout: timings.readLimit, cleanup: cleanup))
        usageRead = UsageRead(
            api: api, settings: settings, timings: timings, http: http, vault: vault, log: log,
            readers: usageReaders, testedVersions: testedVersions,
            readGate: ConcurrencyGate(
                limit: maxConcurrentUsageReads,
                adaptiveLimit: UsageRead.adaptiveConcurrencyLimit(
                    base: maxConcurrentUsageReads, readLimit: timings.readLimit)))
        installer = ToolInstaller(settings: settings, timings: timings, fetch: fetch)
        let session = PipedHostedSession()
        hostedSession = session
        hostedApps = HostedApps(
            api: api,
            hosting: hosting ?? HostedApps.hosting(settings: settings, session: session),
            settings: settings, timings: hostedTimings, log: log)
    }

    /// Does one request; nil when the helper is stopping, or when the
    /// request answers through its own commands (snapshot_work,
    /// build_image and deploy_app), whose result the server refuses.
    func handle(_ request: HelperRequest) async -> HelperRequestResult? {
        guard !Task.isCancelled else { return nil }
        if request.kind != .stopSeat, let credentialID = request.credentialID,
           cleanup.requests.isForgotten(credentialID) {
            return await rejectForgotten(request)
        }
        let result: HelperRequestResult
        switch request.kind {
        case .startSeat: result = await launcher.start(request)
        case .stopSeat: result = await launcher.stop(request)
        case .runAddChecks:
            cleanup.addBegan(request)
            result = await checks.add(request)
        case .verify: result = await checks.verify(request)
        case .installTool: result = await installer.handle(request)
        case .openSignIn: result = await checks.signInAgain(request)
        case .readUsage: result = await usageRead.run(request)
        case .snapshotWork, .buildImage, .deployApp, .setShare, .removeApp, .renameApp, .readAppName:
            // The first three answer through their own commands: no result.
            guard let answered = await hostedApps.handle(request) else { return nil }
            result = answered
        }
        if Task.isCancelled {
            if cleanup.requests.isRequestCancelled(request.id), result.outcome == .failed {
                return result
            }
            // Nothing is reported for it, so nothing it saved may stay.
            await resultNotAccepted(request, result)
            return nil
        }
        return result
    }

    /// A finished Add's result was never sent or was definitively refused.
    /// Undo the saved token or signed-in account folder for this attempt.
    func resultNotAccepted(_ request: HelperRequest, _ result: HelperRequestResult) async {
        guard request.kind == .runAddChecks, result.outcome == .finished else { return }
        cleanup.rollBackAdd(request)
    }

    private func rejectForgotten(_ request: HelperRequest) async -> HelperRequestResult {
        let check: HelperCheck
        switch request.kind {
        case .readUsage: check = .readingTaken
        default: check = request.params.credentialKind == .apiToken ? .tokenWorks : .signedIn
        }
        var run = CheckRun(request: request, api: api, log: log)
        return await run.fail(check, .notSignedIn)
    }

    /// Runs the request loop until `401` or `shutdown()`, and answers the
    /// helper's exit code. First it removes what runs on an API token left
    /// under `<support folder>/runs/`: no run of this helper has started yet
    /// (FR-069, ADR 0024 item 4), and the build and push folders a stopped
    /// helper left under `<support folder>/hosted/`, a push's registry
    /// credential among them. Then it deletes the local credentials of
    /// its workspace the server does not list, before the loop's first look,
    /// so that no add of this helper saves anything while it does
    /// (`StartupCredentialSweep`).
    func run() async -> Int32 {
        removeLeftoverRunFolders()
        let scratch = hostedApps.removeLeftoverScratch()
        if scratch > 0 { log.info("removed \(scratch) leftover hosted build or push folder(s)") }
        _ = await StartupCredentialSweep(api: api, cleanup: cleanup, limit: timings.readLimit, log: log).run()
        let loop = RequestLoop(
            api: api, timings: timings, log: log, running: cleanup.requests,
            onUnaccepted: { [self] request, result in await resultNotAccepted(request, result) }
        ) { [self] request in
            await handle(request)
        }
        let task = Task { await loop.run() }
        guard loopTask.set(task) else {
            task.cancel()
            _ = await task.value
            return HelperExitCode.stopped
        }
        let end = await task.value
        if end == .unauthorized { await launcher.stopAll() }
        return HelperExitCode.code(for: end)
    }

    func removeLeftoverRunFolders() {
        do {
            let removed = try RunFolders.removeAll(supportFolder: settings.supportFolder.path)
            if removed > 0 { log.info("removed \(removed) leftover run folder(s)") }
        } catch {
            log.warning("leftover run folders were not all removed: \(error)")
        }
    }

    /// Ends the loop and every request in it, and stops every run; each
    /// run releases what it holds and is reported stopped.
    func shutdown() async {
        loopTask.cancel()
        await launcher.stopAll()
    }
}

/// The request loop's task, which `shutdown()` may cancel before or after
/// it starts.
private final class LoopTask: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<LoopEnd, Never>?
    private var cancelled = false

    /// False when shutdown came first.
    func set(_ task: Task<LoopEnd, Never>) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            self.task = task
            return true
        }
    }

    func cancel() {
        let task = lock.withLock {
            cancelled = true
            return self.task
        }
        task?.cancel()
    }
}

/// The helper's program: reads its configuration, starts the loop, stops
/// its runs on a stop signal or when the app is gone, and exits.
enum HelperMain {
    static func run() async -> Int32 {
        let log = Log(component: "helper")
        let executable = Bundle.main.executableURL?.path
            ?? CommandLine.arguments.first ?? "LeverageHelper"
        // The token is the first line of standard input, before the local
        // channel's messages; never the environment, which any process of
        // the same user can read.
        let token: String
        do {
            token = try LocalChannel.readHelperToken(from: STDIN_FILENO)
        } catch {
            log.error("\(error); the helper does not start")
            return HelperExitCode.configuration
        }
        let configuration: HelperConfiguration
        do {
            configuration = try HelperConfiguration(
                helperToken: token, environment: ProcessInfo.processInfo.environment, executablePath: executable)
        } catch HelperConfiguration.Failure.missingHelperToken {
            log.error("no helper token on standard input; the helper does not start")
            return HelperExitCode.configuration
        } catch HelperConfiguration.Failure.apiAddressRefused {
            log.error("the local API's address is not this build's; the helper does not start")
            return HelperExitCode.configuration
        } catch {
            log.error("provider API override refused; the helper does not start")
            return HelperExitCode.configuration
        }
        // Before any call: what an earlier version's URL cache kept of this
        // program's calls, the helper's token included.
        LeftoverURLCache.remove()
        let api = HelperClient(baseURL: configuration.settings.apiBaseURL, helperToken: configuration.helperToken)
        var timings = HelperTimings.standard
        timings.readLimit = configuration.readTimeout
        let vault = TokenVaults.make(
            executableURL: URL(fileURLWithPath: executable), environment: configuration.settings.environment)
        let runtime = HelperRuntime(
            api: api, settings: configuration.settings, timings: timings, log: log,
            vault: vault, http: configuration.providerHTTP)

        let stopping = Stopping(runtime: runtime)
        let signals = StopSignals.install([SIGTERM, SIGINT], log: log) {
            log.info("asked to stop")
            stopping.begin()
        }
        let watch = HelperParent.watch {
            log.warning("the app that started the helper is gone; stopping")
            stopping.begin()
        }

        log.info("started, version \(leverageMacVersion)")
        let channel = LocalChannel(cleanup: runtime.cleanup, hostedSession: runtime.hostedSession, log: log)
        let input = Task { await channel.run(input: .standardInput) }
        let code = await runtime.run()
        input.cancel()
        await input.value
        await stopping.finished()
        watch?.cancel()
        for source in signals { source.cancel() }
        log.info("stopped")
        return code
    }
}

/// The helper's watch on the app that started it (PK-8), as a runner's on
/// its helper (`RunnerParent`).
enum HelperParent {
    /// Watches `parent`. When there is no parent to watch (it is already
    /// launchd, pid 1: the app died between starting the helper and the
    /// helper's first lines, since the app starts the helper itself), `onGone`
    /// is called at once and the answer is nil, so no helper runs on with
    /// its token unwatched.
    static func watch(
        parent: pid_t = getppid(), interval: Duration = .seconds(2), onGone: @escaping @Sendable () -> Void
    ) -> ParentWatch? {
        guard parent > 1 else {
            onGone()
            return nil
        }
        let watch = ParentWatch(watching: parent, interval: interval, onGone: onGone)
        watch.start()
        return watch
    }
}

/// Runs `shutdown()` once, whatever asks first.
private final class Stopping: @unchecked Sendable {
    private let runtime: HelperRuntime
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    init(runtime: HelperRuntime) { self.runtime = runtime }

    func begin() {
        lock.withLock {
            guard task == nil else { return }
            task = Task { [runtime] in await runtime.shutdown() }
        }
    }

    func finished() async {
        let task = lock.withLock { self.task }
        await task?.value
    }
}
