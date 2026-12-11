import Foundation
import LeverageKit

/// The three checks of a login, in order (L602, IN-23): the tool is
/// installed, the account is signed in, a test prompt gets an answer. Each
/// check's state is reported while it runs; the result goes back to the
/// request loop.
///
/// Add waits for the owner: for a missing tool to be installed (from the
/// pop-up, or by hand where Leverage cannot install it, PV-5) and for the
/// sign-in in the provider's own window (PV-4), looking again on its own
/// for up to 10 minutes (CL-19). A failed add deletes the folder it made
/// (CL-18). The unverified login remains available for Retry.
///
/// Verify is the same checks with no waiting: a missing tool or a signed-out
/// account fails at once, no sign-in is opened, and the folder is kept.
///
/// Sign in again (plan HE-36) is milestone 2's sign-in wait followed by the
/// verify checks: a missing tool fails at once, a signed-out account opens
/// the provider's own sign-in and waits for it as Add does, and the
/// account's folder is kept whatever the result. A login whose folder is
/// gone gets a new, empty one to sign in to.
struct AddChecks: Sendable {
    /// Which of the three requests runs the checks.
    enum Mode: Sendable {
        case add, verify, signInAgain

        /// Waits for the owner to install a missing tool.
        var waitsForInstall: Bool { self == .add }
        /// Opens the provider's sign-in and waits for the owner.
        var waitsForSignIn: Bool { self != .verify }
    }

    let api: any HelperAPI
    let settings: HelperSettings
    let timings: HelperTimings
    let prober: any TestPrompting
    let log: Log
    var cleanup: CredentialCleanup? = nil
    var tokens: TokenChecks? = nil
    var pendingSignInCodes: PendingSignInCodes? = nil
    var openSignInURL: SignInWindow.OpenURL? = nil
    static let defaultMaxConcurrentVerifies = 8

    var facts = AccountFacts()
    var signInGate = ProviderSignInGate()
    var verifyGate = ConcurrencyGate(
        limit: AddChecks.defaultMaxConcurrentVerifies,
        adaptiveLimit: UsageRead.adaptiveConcurrencyLimit(
            base: AddChecks.defaultMaxConcurrentVerifies,
            readLimit: .seconds(30),
            targetDrainWindow: .seconds(120),
            maxCap: 20))

    var locator: ToolLocator { ToolLocator(settings: settings, timings: timings) }
    var folders: AccountFolders { AccountFolders(supportFolder: settings.supportFolder) }

    func add(_ request: HelperRequest) async -> HelperRequestResult {
        await run(request, mode: .add)
    }

    func verify(_ request: HelperRequest) async -> HelperRequestResult {
        await verifyGate.withPermit {
            await run(request, mode: .verify)
        } ?? CheckRun(request: request, api: api, log: log).result(.failed)
    }

    func signInAgain(_ request: HelperRequest) async -> HelperRequestResult {
        await run(request, mode: .signInAgain)
    }

    private static let loginChecks: [HelperCheck] = [.toolInstalled, .signedIn, .testPrompt]

    private func run(_ request: HelperRequest, mode: Mode) async -> HelperRequestResult {
        var run = CheckRun(request: request, api: api, log: log)
        guard let credential = request.credentialID, let provider = request.params.provider else {
            return await run.fail(.toolInstalled, .notInstalled)
        }
        if request.params.credentialKind == .apiToken {
            guard let tokens, mode != .signInAgain else { return await run.fail(.tokenWorks, .notSignedIn) }
            return await tokenChecks(tokens, provider: provider, credential: credential, mode: mode, run: &run)
        }
        guard let entry = ProviderCatalog.entry(for: provider.rawValue) else {
            return await run.fail(.toolInstalled, .notInstalled)
        }
        for check in Self.loginChecks {
            await run.report(HelperCheckProgress(check: check, state: .waiting))
        }

        // The account's own folder, for a provider that keeps one.
        var folder: URL?
        if entry.accountFolderVariable.value != nil {
            folder = folders.existing(for: credential)
            if mode == .verify, folder == nil { return await run.fail(.signedIn, .notSignedIn) }
            if mode == .add || folder == nil {
                do {
                    if let cleanup {
                        folder = try cleanup.createFolder(for: credential)
                    } else {
                        folder = try folders.createFresh(for: credential)
                    }
                } catch {
                    log.error("could not make the folder of credential \(credential.contractString)")
                    return await run.fail(.signedIn, .rejected)
                }
            }
        }
        let result = await checks(entry, provider: provider, folder: folder, mode: mode, run: &run)
        if result.outcome == .failed, mode == .add {
            folders.remove(for: credential)
        }
        return result
    }

    private func checks(
        _ entry: ProviderEntry, provider: Provider, folder: URL?, mode: Mode, run: inout CheckRun
    ) async -> HelperRequestResult {
        // 1. Installed.
        let tool: LocatedTool
        switch await installedCheck(entry, mode: mode, run: &run) {
        case .success(let located): tool = located
        case .failure(let failed): return failed.result
        }

        // 2. Signed in, to this account's isolated settings folder (or shared
        // sign-in when a descriptor declares no account folder variable).
        await run.report(HelperCheckProgress(check: .signedIn, state: .running))
        let status = ToolStatus(locator: locator, prober: prober, settings: settings)
        let probe: @Sendable () async -> SignInProbeResult = {
            await status.checkSignIn(entry, tool: tool, accountFolder: folder)
        }
        if await !probe().signedIn {
            if !mode.waitsForSignIn { return await run.fail(.signedIn, .notSignedIn) }
            let credentialID = run.request.credentialID
            let reporter = run
            let signInDeadline = ContinuousClock.now + timings.waitAtMost
            let acquiredResult: Bool? = await signInGate.withLock(for: provider, until: signInDeadline) {
                guard !Task.isCancelled else { return false }
                let remaining = signInDeadline - ContinuousClock.now
                guard remaining > .zero else { return false }
                await reporter.report(HelperCheckProgress(check: .signedIn, state: .waitingForSignIn))
                var windowTimings = timings
                windowTimings.waitAtMost = remaining
                let codes = cleanup?.pendingSignInCodes ?? pendingSignInCodes ?? PendingSignInCodes()
                let window = SignInWindow(
                    locator: locator, timings: windowTimings, pendingCodes: codes, log: log, openURL: openSignInURL)
                return await window.waitForSignIn(
                    entry, tool: tool, accountFolder: folder, credentialID: credentialID, probe: probe
                )
            }
            guard let signedIn = acquiredResult else {
                return await run.fail(.signedIn, .timedOut)
            }
            guard signedIn else {
                return await run.fail(.signedIn, Task.isCancelled ? .timedOut : .notSignedIn)
            }
        }
        await run.pass(.signedIn)

        // 3. Answering. Where the sign-in check was a test prompt, it was
        // answered already.
        await run.report(HelperCheckProgress(check: .testPrompt, state: .running))
        if case .testPrompt = entry.status.value.reading {
            // Answered by the sign-in check above.
        } else {
            let outcome = await prober.probe(entry, tool: tool, accountFolder: folder, settings: settings)
            if !outcome.answered {
                return await run.fail(.testPrompt, .noAnswer, detail: outcome.detail)
            }
        }
        await run.pass(.testPrompt)
        if mode != .signInAgain, !Task.isCancelled {
            let work = settings.supportFolder.appendingPathComponent("reads", isDirectory: true)
                .appendingPathComponent(UUID().contractString, isDirectory: true)
            let files = FileManager.default
            if (try? files.createDirectory(
                at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil {
                defer { try? files.removeItem(at: work) }
                run.facts = await facts.read(ReaderAccount(
                    entry: entry, tool: tool, accountFolder: folder,
                    environment: locator.toolEnvironment(entry, toolPath: tool.path, accountFolder: folder),
                    workingDirectory: work, deadline: ContinuousClock.now + timings.commandLimit))
            }
        }
        return run.result(.finished)
    }

    /// A missing tool fails the check, or, for an Add, waits for the owner
    /// to install it, from the pop-up or by hand (PV-5).
    private func installedCheck(
        _ entry: ProviderEntry, mode: Mode, run: inout CheckRun
    ) async -> Result<LocatedTool, NotInstalled> {
        await run.report(HelperCheckProgress(check: .toolInstalled, state: .running))
        var found = await locator.locate(entry)
        if found == nil {
            let offer = Self.offer(for: entry)
            if !mode.waitsForInstall {
                return .failure(NotInstalled(result: await run.fail(.toolInstalled, .notInstalled, install: offer)))
            }
            await run.report(HelperCheckProgress(check: .toolInstalled, state: .waitingForInstall, install: offer))
            let locator = self.locator
            let appeared = await Waiting.until(every: timings.lookEvery, atMost: timings.waitAtMost) {
                await locator.locate(entry) != nil
            }
            found = appeared ? await locator.locate(entry) : nil
        }
        guard let tool = found else {
            return .failure(NotInstalled(result: await run.fail(.toolInstalled, .notInstalled, install: Self.offer(for: entry))))
        }
        run.toolVersion = tool.version
        await run.pass(.toolInstalled)
        return .success(tool)
    }

    /// The failed result of a missing tool, as an `Error` for a `Result`.
    private struct NotInstalled: Error { let result: HelperRequestResult }

    /// A token's checks. A token whose provider carries out work runs on a
    /// command-line harness, opencode (ADR 0024), so it is first checked for
    /// that tool, as a login is for its own, with the same offer to install
    /// it. The pasted token is taken before any wait for an install, since
    /// it waits in the helper's memory for a short time only.
    private func tokenChecks(
        _ tokens: TokenChecks, provider: Provider, credential: UUID, mode: Mode, run: inout CheckRun
    ) async -> HelperRequestResult {
        guard ProviderTables.generated.runsWork(provider), let entry = ProviderCatalog.entry(for: provider.rawValue)
        else {
            return await tokens.run(provider, credentialID: credential, adding: mode == .add, check: &run)
        }
        for check in [HelperCheck.toolInstalled, .tokenWorks] {
            await run.report(HelperCheckProgress(check: check, state: .waiting))
        }
        let adding = mode == .add
        switch await tokens.token(for: provider, credentialID: credential, adding: adding) {
        case .failure(let failed):
            return Task.isCancelled ? run.result(.failed) : await run.fail(.tokenWorks, failed.failure)
        case .success(let token):
            if case .failure(let failed) = await installedCheck(entry, mode: mode, run: &run) { return failed.result }
            return await tokens.verify(token, credentialID: credential, adding: adding, check: &run)
        }
    }

    /// What would be installed and from where, or that Leverage cannot
    /// install it (PV-5).
    static func offer(for entry: ProviderEntry) -> InstallOffer {
        guard let installer = entry.installer.value else {
            return InstallOffer(installable: false, what: entry.toolDisplayName, sourceURL: nil)
        }
        return InstallOffer(installable: true, what: entry.toolDisplayName, sourceURL: installer.url)
    }
}

/// One request's checks so far and its progress reports.
struct CheckRun: Sendable {
    let request: HelperRequest
    let api: any HelperAPI
    let log: Log
    var checks: [HelperCheckResult] = []
    var toolVersion: String?
    var facts = AccountFacts.Result()

    init(request: HelperRequest, api: any HelperAPI, log: Log) {
        self.request = request
        self.api = api
        self.log = log
    }

    /// Reports one check's state, with a key of its own; a failed report is
    /// logged and the checks go on (the result is what counts).
    func report(_ progress: HelperCheckProgress) async {
        guard !Task.isCancelled else { return }
        do {
            _ = try await api.reportRequestProgress(requestID: request.id, progress, key: IdempotencyKey())
        } catch {
            log.warning("could not report \(progress.check.rawValue) of request \(request.id.contractString)")
        }
    }

    mutating func pass(_ check: HelperCheck) async {
        await report(HelperCheckProgress(check: check, state: .passed))
        checks.append(HelperCheckResult(check: check, passed: true))
    }

    mutating func fail(
        _ check: HelperCheck, _ failure: HelperCheckFailure, install: InstallOffer? = nil, detail: String? = nil
    ) async -> HelperRequestResult {
        // Provider diagnostics are allowed on post-sign-in checks only (`test_prompt`, `token_works`),
        // never on `.signedIn` (IN-25 / E2E safety) or `.toolInstalled`.
        let safeDetail = (check == .testPrompt || check == .tokenWorks) ? detail : nil
        await report(HelperCheckProgress(
            check: check, state: .failed, failure: failure, install: install, detail: safeDetail))
        checks.append(HelperCheckResult(check: check, passed: false, failure: failure, detail: safeDetail))
        return result(.failed)
    }

    func result(_ outcome: HelperRequestOutcome) -> HelperRequestResult {
        HelperRequestResult(
            outcome: outcome, checks: checks, toolVersion: toolVersion,
            plan: facts.plan.flatMap { $0.unicodeScalars.count <= 40 ? $0 : nil },
            accountEmail: facts.email.flatMap { $0.unicodeScalars.count <= 254 ? $0 : nil })
    }
}
