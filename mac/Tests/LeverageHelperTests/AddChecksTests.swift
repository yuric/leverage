import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The three login checks of Add credential and Verify (L602-L606, IN-23,
/// PV-3, PV-4, CL-19), per provider, against the stand-ins.
@Suite("Add checks", .timeLimit(.minutes(Patience.minutes(1))))
struct AddChecksTests {
    private func addRequest(_ provider: Provider, credential: UUID = UUID()) -> HelperRequest {
        helperRequest(.runAddChecks, credential: credential, params: .init(provider: provider, credentialKind: .login))
    }

    private func verifyRequest(_ provider: Provider, credential: UUID) -> HelperRequest {
        helperRequest(.verify, credential: credential, params: .init(provider: provider, credentialKind: .login))
    }

    private func allPassed(_ result: HelperRequestResult) -> Bool {
        result.outcome == .finished
            && result.checks == [
                HelperCheckResult(check: .toolInstalled, passed: true),
                HelperCheckResult(check: .signedIn, passed: true),
                HelperCheckResult(check: .testPrompt, passed: true),
            ]
    }

    // MARK: Signed out, then signed in on its own

    @Test(
        "installed, signed out, then signed in in the provider's own window: the add goes on with no Retry",
        arguments: [Provider.claude, .codex, .grok])
    func signsInOnItsOwn(provider: Provider) async throws {
        let rig = try HelperRig()
        let request = addRequest(provider)

        let result = await rig.checks().add(request)

        #expect(allPassed(result))
        #expect(result.toolVersion?.isEmpty == false)

        let states = rig.progress(of: request.id).filter { $0.check == .signedIn }.map(\.state)
        #expect(states.contains(.waitingForSignIn))
        #expect(states.last == .passed)

        let entry = ProviderCatalog.entry(for: provider.rawValue)!
        let calls = try rig.tools.calls().filter { $0.tool == entry.toolName }
        #expect(calls.contains { $0.argv == entry.signIn.value.arguments })
    }

    @Test("a login with its own folder is signed in to the folder the helper made, never to the Mac's")
    func signsInToItsOwnFolder() async throws {
        let rig = try HelperRig()
        let credential = UUID()

        let result = await rig.checks().add(addRequest(.claude, credential: credential))

        #expect(allPassed(result))
        let folder = try #require(rig.folders.existing(for: credential))
        #expect(rig.tools.isSignedIn("claude", accountFolder: folder))
        #expect(!rig.tools.isSignedIn("claude"))
        // Every call but the version's is about this account.
        for call in try rig.tools.calls() where call.tool == "claude" && call.argv != ["--version"] {
            #expect(call.env["CLAUDE_CONFIG_DIR"] == folder.path)
        }
    }

    @Test("Gemini launches one interactive login, opens the verified Google URL once, writes the pasted code without polling prompts, and passes")
    func geminiPasteCodeSignIn() async throws {
        let rig = try HelperRig()
        let request = addRequest(.gemini)
        let credential = try #require(request.credentialID)
        let pendingCodes = PendingSignInCodes()
        let captured = CapturedLog()
        let openedURLs = Locked<[URL]>([])
        var checks = AddChecks(api: rig.api, settings: rig.settings, timings: fastTimings,
                               prober: StandInPrompt(), log: captured.log)
        checks.pendingSignInCodes = pendingCodes
        checks.openSignInURL = { url in
            openedURLs.update { $0.append(url) }
            return true
        }
        let code = "4/0AeanS0madeUpStandInCode"
        let paster = Task {
            _ = await eventually {
                !openedURLs.value.isEmpty
                    && rig.progress(of: request.id).contains { $0.state == .waitingForSignIn }
            }
            await pendingCodes.insert(code, credentialID: credential)
        }

        let result = await checks.add(request)
        await paster.value

        #expect(allPassed(result))
        #expect(openedURLs.value.count == 1)
        #expect(openedURLs.value.first?.host == "accounts.google.com")
        let calls = try rig.tools.calls().filter { $0.tool == "agy" }
        let loginCalls = calls.filter { $0.argv.isEmpty && $0.env["AGY_CLI_CDE_AUTH_ACTION"] == "login" }
        #expect(loginCalls.count == 1)
        let prompts = calls.filter { $0.argv.first == "-p" }
        // Only the initial check (signed out) and the post-code verification check (signed in);
        // zero background -p polls while waiting and no AGY_CLI_CDE_AUTH_ACTION leaked into -p runs.
        #expect(prompts.count == 2)
        #expect(prompts.allSatisfy { $0.env["AGY_CLI_CDE_AUTH_ACTION"] == nil })
        let states = rig.progress(of: request.id).filter { $0.check == .signedIn }.map(\.state)
        #expect(states.contains(.waitingForSignIn))
        #expect(states.last == .passed)
        #expect(!captured.text.contains(code))
        #expect(!captured.text.contains("accounts.google.com"))
        #expect(!rig.everythingSent().contains(code))
        // Antigravity is one sign-in for the Mac: no folder is made for it.
        #expect(rig.folders.existing(for: credential) == nil)
    }

    @Test("Gemini retries cleanly within the sign-in window when a pasted authorization code is rejected")
    func geminiInvalidCodeThenRetry() async throws {
        let rig = try HelperRig()
        let request = addRequest(.gemini)
        let credential = try #require(request.credentialID)
        let pendingCodes = PendingSignInCodes()
        let openedCount = Locked(0)
        var checks = AddChecks(api: rig.api, settings: rig.settings, timings: fastTimings,
                               prober: StandInPrompt(), log: quietLog)
        checks.pendingSignInCodes = pendingCodes
        checks.openSignInURL = { _ in
            openedCount.update { $0 += 1 }
            return true
        }
        let paster = Task {
            _ = await eventually { openedCount.value == 1 }
            await pendingCodes.insert("invalid-standin-code", credentialID: credential)
            _ = await eventually { openedCount.value == 2 }
            await pendingCodes.insert("valid-standin-code", credentialID: credential)
        }

        let result = await checks.add(request)
        await paster.value

        #expect(allPassed(result))
        #expect(openedCount.value == 2)
    }

    @Test("Gemini refuses a disallowed sign-in URL without opening the browser or logging it")
    func geminiRefusesDisallowedURL() async throws {
        let rig = try HelperRig()
        let fakeURL = "https://evil.example.invalid/phish?secret=1"
        let agyTool = rig.tools.tool("agy")
        let script = """
            #!/bin/sh
            if [ "$1" = "--version" ]; then echo "0.0.1-standin"; exit 0; fi
            if [ "$1" = "-p" ]; then echo '{"status":"ERROR","response":"","error":"not authenticated"}'; exit 1; fi
            echo "Visit \(fakeURL)"
            exit 0
            """
        try Data(script.utf8).write(to: agyTool)
        let opened = Locked(false)
        let captured = CapturedLog()
        var checks = AddChecks(api: rig.api, settings: rig.settings, timings: fastTimings,
                               prober: StandInPrompt(), log: captured.log)
        checks.openSignInURL = { _ in
            opened.value = true
            return true
        }

        let result = await checks.add(addRequest(.gemini))

        #expect(result.outcome == .failed)
        #expect(result.checks.last == HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn))
        #expect(!opened.value)
        #expect(!captured.text.contains("evil.example.invalid"))
    }

    @Test("a Gemini sign-in that never comes fails as not signed in when the wait ends")
    func geminiNeverSignedIn() async throws {
        let rig = try HelperRig()
        var timings = fastTimings
        timings.waitAtMost = .milliseconds(600)
        let request = addRequest(.gemini)
        let opened = Locked(0)
        var checks = rig.checks(timings: timings)
        checks.openSignInURL = { _ in
            opened.update { $0 += 1 }
            return true
        }

        let result = await checks.add(request)

        #expect(opened.value == 1)
        #expect(result.outcome == .failed)
        #expect(result.checks.last == HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn))
        #expect(rig.progress(of: request.id).last
            == HelperCheckProgress(check: .signedIn, state: .failed, failure: .notSignedIn))
    }

    @Test("cancelling Gemini sign-in while agy is exchanging a submitted code stops the child promptly without calling look again")
    func geminiCancelDuringCodeExchangeStopsChild() async throws {
        let rig = try HelperRig()
        let traceFile = rig.folder.url.appendingPathComponent("agy-cancel-trace.txt")
        let agyTool = rig.tools.tool("agy")
        let script = """
            #!/bin/sh
            if [ "$1" = "--version" ]; then echo "0.0.1-standin"; exit 0; fi
            if [ "$1" = "-p" ]; then
                echo "probe" >> '\(traceFile.path)'
                echo '{"status":"ERROR","response":"","error":"authentication required"}'
                exit 1
            fi
            echo "https://accounts.google.com/o/oauth2/auth?client_id=test"
            IFS= read -r _code
            echo "code_read" >> '\(traceFile.path)'
            sleep 30
            exit 0
            """
        try Data(script.utf8).write(to: agyTool)

        var timings = fastTimings
        timings.waitAtMost = .seconds(30)
        let pendingCodes = PendingSignInCodes()
        let opened = Locked(false)
        let startedAt = ContinuousClock.now
        var checks = AddChecks(api: rig.api, settings: rig.settings, timings: timings,
                               prober: StandInPrompt(), log: quietLog)
        checks.pendingSignInCodes = pendingCodes
        checks.openSignInURL = { _ in
            opened.value = true
            return true
        }
        let request = addRequest(.gemini)
        let credential = try #require(request.credentialID)

        let task = Task { await checks.add(request) }
        #expect(await eventually { opened.value })
        await pendingCodes.insert("4/0AeanS0blockingExchangeCode", credentialID: credential)
        #expect(await eventually {
            ((try? String(contentsOf: traceFile, encoding: .utf8)) ?? "").contains("code_read")
        })
        task.cancel()
        let result = await task.value

        #expect(ContinuousClock.now - startedAt < .seconds(5))
        #expect(result.outcome == .failed)
        let events = ((try? String(contentsOf: traceFile, encoding: .utf8)) ?? "").split(separator: "\n")
        #expect(events.filter { $0 == "probe" }.count == 1)
    }

    @Test("extractSignInURL strips CSI final bytes and OSC sequences, rejects HTTP, and preserves invalid character rejection")
    func signInURLExtractionAndANSIStripping() {
        let signIn = ProviderCatalog.entry(for: "gemini")!.signIn.value
        let validURL = "https://accounts.google.com/o/oauth2/auth?response_type=code&client_id=test"
        let ansiLine = "\u{1B}]0;Sign in\u{07}\u{1B}[?25l\u{1B}[1;34m\u{1B}[0~\(validURL)\u{1B}[0m\u{1B}]8;;\u{1B}\\"
        #expect(SignInWindow.extractSignInURL(from: ansiLine, allowing: signIn)?.absoluteString == validURL)
        #expect(SignInWindow.extractSignInURL(
            from: "http://accounts.google.com/o/oauth2/auth", allowing: signIn) == nil)
        #expect(SignInWindow.extractSignInURL(
            from: "https://accounts.google.com/bad\\path[1]invalid", allowing: signIn) == nil)
    }

    // MARK: Missing tool

    @Test("a missing tool names what would be installed and from where, and fails when the wait ends")
    func missingToolNamesWhatAndFromWhere() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        var timings = fastTimings
        timings.waitAtMost = .milliseconds(500)
        let request = addRequest(.claude)

        let result = await rig.checks(timings: timings).add(request)

        let offer = InstallOffer(
            installable: true, what: "Claude Code", sourceURL: URL(string: "https://claude.ai/install.sh"))
        let progress = rig.progress(of: request.id).filter { $0.check == .toolInstalled }
        #expect(progress.contains(HelperCheckProgress(check: .toolInstalled, state: .waitingForInstall, install: offer)))
        #expect(progress.last
            == HelperCheckProgress(check: .toolInstalled, state: .failed, failure: .notInstalled, install: offer))
        #expect(result.outcome == .failed)
        #expect(result.checks == [HelperCheckResult(check: .toolInstalled, passed: false, failure: .notInstalled)])
        // CL-18: the folder made for the add is gone.
        #expect(rig.folders.existing(for: request.credentialID!) == nil)
    }

    @Test("a missing tool the owner installs by hand instead of Install is found, and the add goes on")
    func manualInstallKeepsLooking() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let request = addRequest(.grok)
        let into = rig.toolDir.appendingPathComponent("grok")
        let launcher = "#!/bin/sh\nexec '\(rig.tools.tool("grok").path)' \"$@\"\n"
        // The owner installs it by hand once the helper says it is waiting.
        let installer = Task {
            _ = await eventually { rig.progress(of: request.id).contains { $0.state == .waitingForInstall } }
            try Data(launcher.utf8).write(to: into)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: into.path)
        }

        let result = await rig.checks().add(request)
        try await installer.value

        let waiting = rig.progress(of: request.id).first { $0.state == .waitingForInstall }
        #expect(waiting?.install == InstallOffer(
            installable: true, what: "Grok Build", sourceURL: URL(string: "https://x.ai/cli/stable")))
        #expect(allPassed(result))
    }

    // MARK: Failures

    @Test("a test prompt that gets no answer fails the add, and the folder made for it is deleted")
    func noAnswerDeletesTheFolder() async throws {
        let rig = try HelperRig()
        let request = addRequest(.codex)

        let result = await rig.checks(prober: FixedPrompt(answer: false)).add(request)

        #expect(result.outcome == .failed)
        #expect(result.checks.last == HelperCheckResult(check: .testPrompt, passed: false, failure: .noAnswer))
        #expect(rig.folders.existing(for: request.credentialID!) == nil)
    }

    // MARK: What leaves the helper

    @Test("no Leverage token reaches a tool, and check progress does not carry account facts or raw status")
    func nothingSecretLeaves() async throws {
        let rig = try HelperRig()

        _ = await rig.checks().add(addRequest(.claude))
        _ = await rig.checks().add(addRequest(.codex))
        _ = await rig.checks().add(addRequest(.grok))

        // What each tool saw (the shell and the system's python3 add a few
        // variables of their own, so this looks for what must not be there).
        for call in try rig.tools.calls() {
            #expect(!call.env.keys.contains { $0.hasPrefix("LEVERAGE_") })
            #expect(call.env["SOME_OTHER_SECRET"] == nil)
            #expect(!call.env.values.contains { $0.contains("lvh_") || $0.contains("lvo_") || $0.contains("lvs_") })
        }
        // What the helper gives a tool is exactly the allow-list (CL-10).
        let locator = ToolLocator(settings: rig.settings, timings: fastTimings)
        let claude = ProviderCatalog.entry(for: "claude")!
        let built = locator.toolEnvironment(
            claude, toolPath: rig.tools.tool("claude").path, accountFolder: rig.folder.path("account"))
        #expect(Set(built.keys) == ["PATH", "HOME", "TMPDIR", "LANG", "USER", "CLAUDE_CONFIG_DIR"])
        let codex = ProviderCatalog.entry(for: "codex")!
        #expect(Set(locator.toolEnvironment(codex, toolPath: rig.tools.tool("codex").path, accountFolder: nil).keys)
            == ["PATH", "HOME", "TMPDIR", "LANG"])
        let sent = rig.everythingSent()
        #expect(!sent.contains(StandIns.statusEmail))
        #expect(!sent.contains(StandIns.statusOrganisation))
        #expect(!sent.contains("lvh_"))
    }

    // MARK: Verify

    @Test("Verify passes a signed-in login and keeps its folder")
    func verifyPasses() async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        try rig.tools.signIn("claude", accountFolder: folder)

        let result = await rig.checks().verify(verifyRequest(.claude, credential: credential))

        #expect(allPassed(result))
        #expect(rig.folders.existing(for: credential) != nil)
    }

    @Test("Verify of a signed-out login fails as not signed in, opens no sign-in, and keeps the folder")
    func verifySignedOut() async throws {
        let rig = try HelperRig()
        let credential = UUID()
        _ = try rig.folders.createFresh(for: credential)

        let result = await rig.checks().verify(verifyRequest(.claude, credential: credential))

        #expect(result.outcome == .failed)
        #expect(result.checks.last == HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn))
        #expect(try !rig.tools.calls().contains { $0.argv == ["auth", "login"] })
        #expect(rig.folders.existing(for: credential) != nil)
    }

    @Test("Verify with no folder for the login fails as not signed in and makes none")
    func verifyWithoutFolder() async throws {
        let rig = try HelperRig()
        let credential = UUID()

        let result = await rig.checks().verify(verifyRequest(.codex, credential: credential))

        #expect(result.outcome == .failed)
        #expect(result.checks.last == HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn))
        #expect(rig.folders.existing(for: credential) == nil)
    }
}

extension AddChecksTests {
    private func tokenChecks(
        _ rig: HelperRig, pending: PendingTokens, vault: MemoryTokenVault, timings: HelperTimings = fastTimings
    ) throws -> (AddChecks, URLSession) {
        let stub = StubURLProtocol.session(host: "generativelanguage.googleapis.com", answer: .init(status: 200, json: "{}"))
        let transport = try ProviderHTTP(
            executableURL: URL(fileURLWithPath: "/test/LeverageHelper"), environment: [:],
            standIn: StubURLProtocol.providerStandIn)
        let checks = AddChecks(
            api: rig.api, settings: rig.settings, timings: timings, prober: FixedPrompt(answer: false), log: quietLog,
            tokens: TokenChecks(pending: pending, vault: vault, http: transport, timeout: Patience.scaled(.seconds(30))))
        return (checks, stub)
    }

    private static let tokenParams = HelperRequestParams(provider: .geminiApi, credentialKind: .apiToken)
    private static let opencodeOffer = InstallOffer(
        installable: true, what: "OpenCode", sourceURL: URL(string: "https://opencode.ai/v2/install"))

    @Test("Add and Verify of a token check opencode is installed, then the token, and never make a folder")
    func tokenAddAndVerify() async throws {
        let rig = try HelperRig()
        let pending = PendingTokens()
        let vault = MemoryTokenVault()
        let credential = UUID()
        await pending.insert(ProviderToken(provider: .geminiApi, value: "LVRG-TOKEN-000000000703"), credentialID: credential)
        let (checks, stub) = try tokenChecks(rig, pending: pending, vault: vault)
        defer { stub.invalidateAndCancel() }

        let add = helperRequest(.runAddChecks, credential: credential, params: Self.tokenParams)
        let added = await checks.add(add)
        let verified = await checks.verify(helperRequest(.verify, credential: credential, params: Self.tokenParams))

        let passed = [
            HelperCheckResult(check: .toolInstalled, passed: true), HelperCheckResult(check: .tokenWorks, passed: true),
        ]
        #expect(added.checks == passed && verified.checks == passed)
        #expect(added.outcome == .finished && verified.outcome == .finished)
        #expect(added.toolVersion?.isEmpty == false)
        #expect(rig.progress(of: add.id).first?.check == .toolInstalled)
        #expect(rig.folders.existing(for: credential) == nil)
        // opencode is only asked its version: no run and no key.
        let calls = try rig.tools.calls()
        #expect(!calls.isEmpty && calls.allSatisfy { $0.tool == "opencode" && $0.argv == ["--version"] })
        #expect(StubURLProtocol.requests(host: "generativelanguage.googleapis.com").count == 2)
    }

    @Test("a token Add with opencode missing offers to install it, keeps the pasted token, and goes on once it appears")
    func tokenAddWaitsForOpencode() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let pending = PendingTokens()
        let vault = MemoryTokenVault()
        let credential = UUID()
        await pending.insert(ProviderToken(provider: .geminiApi, value: "LVRG-TOKEN-000000000704"), credentialID: credential)
        let (checks, stub) = try tokenChecks(rig, pending: pending, vault: vault)
        defer { stub.invalidateAndCancel() }
        let request = helperRequest(.runAddChecks, credential: credential, params: Self.tokenParams)
        let into = rig.toolDir.appendingPathComponent("opencode")
        let launcher = "#!/bin/sh\nexec '\(rig.tools.tool("opencode").path)' \"$@\"\n"
        // The owner installs it once the helper says it is waiting.
        let installer = Task {
            _ = await eventually { rig.progress(of: request.id).contains { $0.state == .waitingForInstall } }
            try Data(launcher.utf8).write(to: into)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: into.path)
        }

        let result = await checks.add(request)
        try await installer.value

        let waiting = rig.progress(of: request.id).first { $0.state == .waitingForInstall }
        #expect(waiting == HelperCheckProgress(check: .toolInstalled, state: .waitingForInstall, install: Self.opencodeOffer))
        #expect(result.outcome == .finished)
        #expect(result.checks == [
            HelperCheckResult(check: .toolInstalled, passed: true), HelperCheckResult(check: .tokenWorks, passed: true),
        ])
        #expect(try vault.read(credentialID: credential)?.value == "LVRG-TOKEN-000000000704")
    }

    @Test("a token Add whose opencode never appears fails as not installed and saves no token")
    func tokenAddWithoutOpencodeFails() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let pending = PendingTokens()
        let vault = MemoryTokenVault()
        let credential = UUID()
        await pending.insert(ProviderToken(provider: .geminiApi, value: "LVRG-TOKEN-000000000705"), credentialID: credential)
        var timings = fastTimings
        timings.waitAtMost = .milliseconds(500)
        let (checks, stub) = try tokenChecks(rig, pending: pending, vault: vault, timings: timings)
        defer { stub.invalidateAndCancel() }
        let request = helperRequest(.runAddChecks, credential: credential, params: Self.tokenParams)

        let result = await checks.add(request)

        #expect(result.outcome == .failed)
        #expect(result.checks == [HelperCheckResult(check: .toolInstalled, passed: false, failure: .notInstalled)])
        #expect(rig.progress(of: request.id).last
            == HelperCheckProgress(check: .toolInstalled, state: .failed, failure: .notInstalled, install: Self.opencodeOffer))
        #expect(try vault.read(credentialID: credential) == nil)
        // The token was never sent to its provider.
        #expect(!rig.progress(of: request.id).contains { $0.check == .tokenWorks && $0.state != .waiting })
    }

    @Test("a token Verify with opencode missing fails at once with the offer, and leaves the token as it was")
    func tokenVerifyWithoutOpencode() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let vault = MemoryTokenVault()
        let credential = UUID()
        try vault.store(ProviderToken(provider: .geminiApi, value: "LVRG-TOKEN-000000000706"), credentialID: credential)
        let (checks, stub) = try tokenChecks(rig, pending: PendingTokens(), vault: vault)
        defer { stub.invalidateAndCancel() }
        let request = helperRequest(.verify, credential: credential, params: Self.tokenParams)

        let result = await checks.verify(request)

        #expect(result.checks == [HelperCheckResult(check: .toolInstalled, passed: false, failure: .notInstalled)])
        #expect(!rig.progress(of: request.id).contains { $0.state == .waitingForInstall })
        #expect(rig.progress(of: request.id).last?.install == Self.opencodeOffer)
        #expect(try vault.read(credentialID: credential) != nil)
    }

    @Test("account facts are asked for after the login checks pass")
    func factsFollowLoginChecks() async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        try rig.tools.signIn("claude", accountFolder: folder)
        let request = verifyRequest(.claude, credential: credential)
        let sawPassedChecks = Locked(false)
        let checks = AddChecks(api: rig.api, settings: rig.settings, timings: fastTimings, prober: FixedPrompt(answer: true),
                               log: quietLog, facts: AccountFacts(read: { account in
            sawPassedChecks.value = account.accountFolder == folder
                && rig.progress(of: request.id).filter { $0.state == .passed }.map(\.check)
                == [.toolInstalled, .signedIn, .testPrompt]
            return .init(plan: "stand-in-plan")
        }))

        let result = await checks.verify(request)
        #expect(allPassed(result))
        #expect(sawPassedChecks.value)
        #expect(result.plan == "stand-in-plan")
    }

    private struct DetailedPrompt: TestPrompting {
        let outcome: ProbeOutcome
        func answers(_ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?, settings: HelperSettings) async -> Bool {
            outcome.answered
        }
        func probe(_ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?, settings: HelperSettings) async
            -> ProbeOutcome {
            outcome
        }
    }

    @Test("a failed test_prompt forwards probe detail to progress and result, while signed_in never keeps detail")
    func testPromptDetailAndSignedInSuppression() async throws {
        let rig = try HelperRig()
        let codex = addRequest(.codex)
        let detail = "The model returned HTTP 429: rate limit reached"
        let failedPrompt = await rig.checks(prober: DetailedPrompt(outcome: ProbeOutcome(answered: false, detail: detail)))
            .add(codex)

        #expect(failedPrompt.outcome == .failed)
        #expect(failedPrompt.checks.last == HelperCheckResult(
            check: .testPrompt, passed: false, failure: .noAnswer, detail: detail))
        #expect(rig.progress(of: codex.id).last == HelperCheckProgress(
            check: .testPrompt, state: .failed, failure: .noAnswer, detail: detail))

        // Gemini runs test prompt during .signedIn check; failed .signedIn must always omit detail.
        let gemini = verifyRequest(.gemini, credential: UUID())
        let failedSignIn = await rig.checks(prober: DetailedPrompt(outcome: ProbeOutcome(answered: false, detail: detail)))
            .verify(gemini)

        #expect(failedSignIn.outcome == .failed)
        #expect(failedSignIn.checks.last == HelperCheckResult(
            check: .signedIn, passed: false, failure: .notSignedIn, detail: nil))
        #expect(rig.progress(of: gemini.id).last == HelperCheckProgress(
            check: .signedIn, state: .failed, failure: .notSignedIn, detail: nil))
    }
}
