import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageHelper
@testable import LeverageKit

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

    @Test("Add Gemini retries an incorrect code with a new login and keeps the other account signed out")
    func geminiDirectAdd() async throws {
        let rig = try HelperRig()
        var scenario = StandInScenario()
        scenario.agyLoginURL = "https://accounts.google.com/o/oauth2/auth?state=made-up-state"
        try rig.tools.write(scenario: scenario)
        let request = addRequest(.gemini)
        let credential = try #require(request.credentialID)
        let other = try rig.folders.createFresh(for: UUID())
        let codes = PendingSignInCodes()
        let attempts = Locked(0)
        var checks = rig.checks()
        checks.pendingSignInCodes = codes
        checks.openSignInURL = { _ in
            let attempt = attempts.update { $0 += 1; return $0 }
            await codes.insert(attempt == 1 ? "bad-code" : "4/made-up-code", credentialID: credential)
            return true
        }

        let result = await checks.add(request)
        #expect(allPassed(result))
        #expect(attempts.value == 2)
        #expect(!rig.tools.isSignedIn("agy", accountFolder: other))
        #expect(rig.tools.isSignedIn("agy", accountFolder: rig.folders.existing(for: credential)))
        #expect(try !rig.tools.calls().contains { $0.argv == ["acp"] })
    }

    @Test("Cancelling direct Gemini sign-in stops the wait and cleans up the new login")
    func geminiCancelDirectAdd() async throws {
        let rig = try HelperRig()
        var scenario = StandInScenario()
        scenario.agyLoginURL = "https://accounts.google.com/o/oauth2/auth?state=made-up-state"
        try rig.tools.write(scenario: scenario)
        let request = addRequest(.gemini)
        let credential = try #require(request.credentialID)
        let opened = Locked(false)
        var checks = rig.checks()
        checks.openSignInURL = { _ in opened.value = true; return true }
        let task = Task { await checks.add(request) }
        #expect(await eventually { opened.value })
        let start = ContinuousClock.now
        task.cancel()
        let result = await task.value
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(result.outcome == .failed)
        #expect(rig.folders.existing(for: credential) == nil)
        #expect(try !rig.tools.calls().contains { $0.argv == ["acp"] })
    }

    @Test("A rejected login link never opens or falls back to the onboarding page")
    func geminiRejectsUntrustedURL() async throws {
        let rig = try HelperRig()
        var scenario = StandInScenario()
        scenario.agyLoginURL = "https://accounts.google.com.example.invalid/o/oauth2/auth?state=made-up-state"
        try rig.tools.write(scenario: scenario)
        let captured = CapturedLog()
        var checks = AddChecks(api: rig.api, settings: rig.settings, timings: fastTimings,
                               prober: StandInPrompt(), log: captured.log)
        checks.openSignInURL = { _ in Issue.record("unexpected link"); return false }
        let start = ContinuousClock.now
        let result = await checks.add(addRequest(.gemini))
        #expect(ContinuousClock.now - start < Patience.scaled(.seconds(5)))
        #expect(result.outcome == .failed)
        #expect(try !rig.tools.calls().contains { $0.argv == ["acp"] })
        #expect(!captured.text.contains("made-up-state"))
        #expect(!rig.everythingSent().contains("made-up-state"))
    }

    @Test("Gemini launches agy acp oauth-personal, skips local open/paste, verifies readiness, and logs nothing sensitive")
    func geminiACPOAuthPersonalHappyPath() async throws {
        let rig = try HelperRig()
        let request = addRequest(.gemini)
        let credential = try #require(request.credentialID)
        let captured = CapturedLog()
        let openedURLs = Locked<[URL]>([])
        var checks = AddChecks(api: rig.api, settings: rig.settings, timings: fastTimings,
                               prober: StandInPrompt(), log: captured.log)
        checks.openSignInURL = { url in
            openedURLs.update { $0.append(url) }
            return true
        }

        let result = await checks.add(request)

        #expect(allPassed(result))
        #expect(openedURLs.value.isEmpty)
        let calls = try rig.tools.calls().filter { $0.tool == "agy" }
        let acpCalls = calls.filter { $0.argv == ["acp"] }
        #expect(acpCalls.count == 1)
        #expect(acpCalls.allSatisfy {
            $0.env["AGY_CLI_CDE_AUTH_ACTION"] == nil
                && $0.env["SSH_CONNECTION"] == nil
                && $0.env["SSH_CLIENT"] == nil
                && $0.env["SSH_TTY"] == nil
        })
        let prompts = calls.filter { $0.argv.first == "-p" }
        // Only the initial check (signed out) and the post-authenticate probe (signed in).
        #expect(prompts.count == 2)
        let acpLog = rig.tools.state.appendingPathComponent("acp-server.jsonl")
        let messages = try String(contentsOf: acpLog, encoding: .utf8).split(separator: "\n").map {
            try JSONDecoder().decode([String: JSONValue].self, from: Data($0.utf8))
        }
        #expect(messages.count == 2)
        #expect(messages[0]["method"] == .string("initialize"))
        #expect(messages[0]["params"]?["protocolVersion"]?.intValue == 1)
        #expect(messages[1]["method"] == .string("authenticate"))
        #expect(messages[1]["params"]?["methodId"] == .string("oauth-personal"))
        let states = rig.progress(of: request.id).filter { $0.check == .signedIn }.map(\.state)
        #expect(states.contains(.waitingForSignIn))
        #expect(states.last == .passed)
        #expect(!captured.text.contains("oauth-personal"))
        #expect(!rig.everythingSent().contains("oauth-personal"))
        // Antigravity isolates each Gemini login in its own HOME folder with file-backed tokens.
        let folder = try #require(rig.folders.existing(for: credential))
        #expect(rig.tools.isSignedIn("agy", accountFolder: folder))
        #expect(!rig.tools.isSignedIn("agy"))
        #expect(acpCalls.allSatisfy {
            $0.env["HOME"] == folder.path && $0.env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1"
        })
    }

    @Test("Gemini falls back from oauth-personal to oauth-business when agy -p reports personal plans are disallowed",
          arguments: [false, true])
    func geminiACPEnterpriseFallback(ineligibleOnStderr: Bool) async throws {
        let rig = try HelperRig()
        try rig.tools.write(scenario: StandInScenario(agyAcp: .init(
            personalIneligibleOnPrompt: true, ineligibleOnStderr: ineligibleOnStderr)))
        let captured = CapturedLog()
        let loggedChecks = AddChecks(api: rig.api, settings: rig.settings, timings: fastTimings,
                                     prober: StandInPrompt(), log: captured.log)
        let request = addRequest(.gemini)

        let result = await loggedChecks.add(request)

        #expect(allPassed(result))
        let acpCalls = try rig.tools.calls().filter { $0.tool == "agy" && $0.argv == ["acp"] }
        #expect(acpCalls.count == 2)
        let acpLog = rig.tools.state.appendingPathComponent("acp-server.jsonl")
        let methods = try String(contentsOf: acpLog, encoding: .utf8).split(separator: "\n").map {
            try JSONDecoder().decode([String: JSONValue].self, from: Data($0.utf8))
        }.compactMap { $0["method"]?.stringValue == "authenticate" ? $0["params"]?["methodId"]?.stringValue : nil }
        #expect(methods == ["oauth-personal", "oauth-business"])
        #expect(!captured.text.contains("Personal plans are not allowed"))
        #expect(!rig.everythingSent().contains("Personal plans are not allowed"))
    }

    @Test("Gemini ACP skips notifications and falls back to oauth-business when oauth-personal returns an enterprise error")
    func geminiACPNotificationsAndErrorFallback() async throws {
        let rig = try HelperRig()
        try rig.tools.write(scenario: StandInScenario(agyAcp: .init(
            notifications: true, personalError: "Personal plans are not allowed for this Google Account")))
        let captured = CapturedLog()
        let checks = AddChecks(api: rig.api, settings: rig.settings, timings: fastTimings,
                               prober: StandInPrompt(), log: captured.log)

        let result = await checks.add(addRequest(.gemini))

        #expect(allPassed(result))
        let acpCalls = try rig.tools.calls().filter { $0.tool == "agy" && $0.argv == ["acp"] }
        #expect(acpCalls.count == 2)
        #expect(!captured.text.contains("Personal plans are not allowed"))
        #expect(!captured.text.contains("session/update"))
    }

    @Test("Gemini ACP falls back across all administrator policy messages on ACP error and stderr probe")
    func geminiACPAdminPolicyFallbacks() async throws {
        let policyMessages = [
            "Personal plans are disabled by administrator policy.",
            "Consumer account sign-in is disabled by administrator policy.",
            "Personal plans are not available for enterprise SSO sign-in.",
            "An enterprise license is required by administrator policy.",
            "Stored plan is not permitted by administrator policy.",
        ]
        for policyMessage in policyMessages {
            // 1. JSON-RPC error from oauth-personal triggers oauth-business fallback.
            let acpRig = try HelperRig()
            try acpRig.tools.write(scenario: StandInScenario(agyAcp: .init(personalError: policyMessage)))
            let acpResult = await acpRig.checks().add(addRequest(.gemini))
            #expect(allPassed(acpResult))
            #expect(try acpRig.tools.calls().filter { $0.tool == "agy" && $0.argv == ["acp"] }.count == 2)

            // 2. Generic JSON error ("Eligibility check failed") must not shadow policy message on stderr.
            let promptRig = try HelperRig()
            try promptRig.tools.write(scenario: StandInScenario(agyAcp: .init(
                personalIneligibleOnPrompt: true,
                ineligibleOnStderr: true,
                ineligibleMessage: policyMessage,
                ineligibleJsonError: "Eligibility check failed")))
            let promptResult = await promptRig.checks().add(addRequest(.gemini))
            #expect(allPassed(promptResult))
            #expect(try promptRig.tools.calls().filter { $0.tool == "agy" && $0.argv == ["acp"] }.count == 2)
        }
    }

    @Test("Gemini ACP still verifies readiness if agy acp teardown exits non-zero or hits the shutdown watchdog")
    func geminiACPSlowOrNonZeroTeardownStillVerifies() async throws {
        // Non-zero exit on stdin EOF after authenticate returned result: {} still runs probe() and succeeds.
        let nonZeroRig = try HelperRig()
        try nonZeroRig.tools.write(scenario: StandInScenario(agyAcp: .init(eofExitCode: 2)))
        let nonZeroResult = await nonZeroRig.checks().add(addRequest(.gemini))
        #expect(allPassed(nonZeroResult))
        #expect(try nonZeroRig.tools.calls().filter { $0.tool == "agy" && $0.argv == ["acp"] }.count == 1)

        // Hang past the 5s shutdown watchdog after authenticate persisted the credential -> terminated and probed cleanly.
        let watchdogRig = try HelperRig()
        try watchdogRig.tools.write(scenario: StandInScenario(agyAcp: .init(hangOnEofSeconds: 10)))
        let watchdogResult = await watchdogRig.checks().add(addRequest(.gemini))
        #expect(allPassed(watchdogResult))
        #expect(try watchdogRig.tools.calls().filter { $0.tool == "agy" && $0.argv == ["acp"] }.count == 1)
    }

    @Test("Gemini ACP skips straight to oauth-business when initialize omits oauth-personal, and fails cleanly if neither is offered")
    func geminiACPAdvertisedAuthMethodsFiltering() async throws {
        // Omitting oauth-personal while advertising oauth-business transitions directly without calling authenticate(oauth-personal).
        let businessOnlyRig = try HelperRig()
        try businessOnlyRig.tools.write(scenario: StandInScenario(agyAcp: .init(authMethods: ["oauth-business"])))
        let businessResult = await businessOnlyRig.checks().add(addRequest(.gemini))
        #expect(allPassed(businessResult))
        let acpLog = businessOnlyRig.tools.state.appendingPathComponent("acp-server.jsonl")
        let methods = try String(contentsOf: acpLog, encoding: .utf8).split(separator: "\n").map {
            try JSONDecoder().decode([String: JSONValue].self, from: Data($0.utf8))
        }.compactMap { $0["method"]?.stringValue == "authenticate" ? $0["params"]?["methodId"]?.stringValue : nil }
        #expect(methods == ["oauth-business"])

        // Advertising neither oauth-personal nor oauth-business fails after initialize with zero loops.
        let unsupportedRig = try HelperRig()
        try unsupportedRig.tools.write(scenario: StandInScenario(agyAcp: .init(authMethods: ["gemini-api-key"])))
        let unsupportedResult = await unsupportedRig.checks().add(addRequest(.gemini))
        #expect(unsupportedResult.outcome == .failed)
        #expect(unsupportedResult.checks.last == HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn))
        #expect(try unsupportedRig.tools.calls().filter { $0.tool == "agy" && $0.argv == ["acp"] }.count == 1)
        let unsupportedLog = unsupportedRig.tools.state.appendingPathComponent("acp-server.jsonl")
        let unsupportedMessages = try String(contentsOf: unsupportedLog, encoding: .utf8).split(separator: "\n").map {
            try JSONDecoder().decode([String: JSONValue].self, from: Data($0.utf8))
        }
        #expect(unsupportedMessages.map { $0["method"]?.stringValue } == ["initialize"])
    }

    @Test("Gemini stops cleanly without looping when account lacks Antigravity access or oauth-business fails")
    func geminiIneligibleStopsWithoutLooping() async throws {
        // 1. No Antigravity access: stops after oauth-personal without retrying or switching to oauth-business.
        let noAccessRig = try HelperRig()
        try noAccessRig.tools.write(scenario: StandInScenario(agyAcp: .init(noAccessOnPrompt: true)))
        let noAccessRequest = addRequest(.gemini)
        let noAccessCaptured = CapturedLog()
        let noAccessResult = await AddChecks(
            api: noAccessRig.api, settings: noAccessRig.settings, timings: fastTimings,
            prober: StandInPrompt(), log: noAccessCaptured.log
        ).add(noAccessRequest)

        #expect(noAccessResult.outcome == .failed)
        #expect(noAccessResult.checks.last == HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn))
        #expect(try noAccessRig.tools.calls().filter { $0.tool == "agy" && $0.argv == ["acp"] }.count == 1)
        #expect(!noAccessCaptured.text.contains("doesn't have access"))

        // 2. Enterprise fallback rejected by oauth-business error: stops after oauth-business.
        let deniedRig = try HelperRig()
        try deniedRig.tools.write(scenario: StandInScenario(agyAcp: .init(
            personalIneligibleOnPrompt: true, businessError: "No enterprise license available")))
        let deniedCaptured = CapturedLog()
        let deniedResult = await AddChecks(
            api: deniedRig.api, settings: deniedRig.settings, timings: fastTimings,
            prober: StandInPrompt(), log: deniedCaptured.log
        ).add(addRequest(.gemini))

        #expect(deniedResult.outcome == .failed)
        #expect(deniedResult.checks.last == HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn))
        #expect(try deniedRig.tools.calls().filter { $0.tool == "agy" && $0.argv == ["acp"] }.count == 2)
        #expect(!deniedCaptured.text.contains("No enterprise license available"))
    }

    @Test("a Gemini sign-in that never answers fails as not signed in when the wait ends")
    func geminiNeverSignedIn() async throws {
        let rig = try HelperRig()
        try rig.tools.write(scenario: StandInScenario(agyAcp: .init(neverAnswersAuthenticate: true)))
        var timings = fastTimings
        timings.waitAtMost = .milliseconds(600)
        let request = addRequest(.gemini)

        let result = await rig.checks(timings: timings).add(request)

        #expect(result.outcome == .failed)
        #expect(result.checks.last == HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn))
        #expect(rig.progress(of: request.id).last
            == HelperCheckProgress(check: .signedIn, state: .failed, failure: .notSignedIn))
    }

    @Test("cancelling Gemini sign-in mid-authenticate stops the agy acp child promptly")
    func geminiCancelDuringACPSessionStopsChild() async throws {
        let rig = try HelperRig()
        try rig.tools.write(scenario: StandInScenario(agyAcp: .init(neverAnswersAuthenticate: true)))
        var timings = fastTimings
        timings.waitAtMost = .seconds(30)
        let startedAt = ContinuousClock.now
        let request = addRequest(.gemini)
        let acpLog = rig.tools.state.appendingPathComponent("acp-server.jsonl")

        let task = Task { await rig.checks(timings: timings).add(request) }
        #expect(await eventually {
            ((try? String(contentsOf: acpLog, encoding: .utf8)) ?? "").contains("\"authenticate\"")
        })
        task.cancel()
        let result = await task.value

        #expect(ContinuousClock.now - startedAt < .seconds(5))
        #expect(result.outcome == .failed)
        let prompts = try rig.tools.calls().filter { $0.tool == "agy" && $0.argv.first == "-p" }
        #expect(prompts.count == 1)
    }

    @Test("Gemini sign-in environment strips SSH variables and keeps /usr/bin:/bin in PATH")
    func geminiSignInEnvironmentExcludesSSHAndIncludesUsrBin() throws {
        let rig = try HelperRig()
        var settings = rig.settings
        settings.environment["SSH_CONNECTION"] = "192.0.2.1 12345 192.0.2.2 22"
        settings.environment["SSH_CLIENT"] = "192.0.2.1 12345 22"
        settings.environment["SSH_TTY"] = "/dev/ttys001"
        let entry = try #require(ProviderCatalog.entry(for: "gemini"))

        let withToolDir = ToolLocator(settings: settings, timings: fastTimings)
            .signInEnvironment(entry, toolPath: rig.tools.tool("agy").path, accountFolder: nil)
        #expect(withToolDir["SSH_CONNECTION"] == nil)
        #expect(withToolDir["SSH_CLIENT"] == nil)
        #expect(withToolDir["SSH_TTY"] == nil)
        #expect(withToolDir["PATH"]?.split(separator: ":").suffix(2) == ["/usr/bin", "/bin"])

        settings.toolDir = nil
        let prodEnv = ToolLocator(settings: settings, timings: fastTimings)
            .signInEnvironment(entry, toolPath: "/usr/local/bin/agy", accountFolder: nil)
        #expect(prodEnv["SSH_CONNECTION"] == nil)
        #expect(prodEnv["SSH_CLIENT"] == nil)
        #expect(prodEnv["SSH_TTY"] == nil)
        #expect(prodEnv["PATH"]?.contains("/usr/bin:/bin") == true)
    }

    @Test("terminal-code SignIn validates OAuth URLs, handles code retry, cancels cleanly, and skips duplicate open when opensBrowserItself is yes in production")
    func terminalCodeAndSkipDuplicateOpen() async throws {
        let rig = try HelperRig()
        let fakeURL = "https://evil.example.invalid/phish?secret=1"
        let customScript = rig.folder.url.appendingPathComponent("terminal-tool.sh")
        let terminalEntry = ProviderEntry(
            id: "terminal-test", displayName: "Terminal Test", toolDisplayName: "Terminal Test",
            toolName: "terminal-tool", accountFolderVariable: Evidenced(nil, .help),
            version: Evidenced(["--version"], .probe),
            status: Evidenced(StatusCheck(arguments: nil, reading: .testPrompt), .help),
            signIn: Evidenced(
                SignIn(
                    arguments: [], opensBrowserItself: .yes, readsFromTerminal: .yes,
                    urlHosts: ["accounts.google.com"]),
                .probe),
            installer: Evidenced(nil, .documented),
            environment: Evidenced([], .probe))

        let phishBody = """
            #!/bin/sh
            echo "Visit \(fakeURL)"
            exit 0
            """
        try Data(phishBody.utf8).write(to: customScript)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: customScript.path)
        let openedPhish = Locked(false)
        let captured = CapturedLog()
        let phishWindow = SignInWindow(
            locator: ToolLocator(settings: rig.settings, timings: fastTimings), timings: fastTimings,
            log: captured.log, openURL: { _ in openedPhish.value = true; return true })
        let phishResult = await phishWindow.waitForSignIn(
            terminalEntry, tool: LocatedTool(path: customScript.path, version: "1.0"), accountFolder: nil,
            credentialID: UUID(), look: { false })
        #expect(!phishResult)
        #expect(!openedPhish.value)
        #expect(!captured.text.contains("evil.example.invalid"))

        // Retry + cancel-free happy path without openSignInURL override and toolDir == nil:
        // opensBrowserItself == .yes must NOT attempt /usr/bin/open on top of the tool.
        let prodScript = rig.folder.url.appendingPathComponent("terminal-prod.sh")
        let attemptsFile = rig.folder.url.appendingPathComponent("terminal-attempts.txt")
        let signedInMarker = rig.folder.url.appendingPathComponent("terminal-signed-in")
        let body = """
            #!/bin/sh
            echo "https://accounts.google.com/o/oauth2/auth?client_id=test"
            IFS= read -r code
            echo "$code" >> '\(attemptsFile.path)'
            if [ "$code" = "good-code" ]; then
                touch '\(signedInMarker.path)'
                exit 0
            fi
            exit 1
            """
        try Data(body.utf8).write(to: prodScript)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: prodScript.path)

        var prodSettings = rig.settings
        prodSettings.toolDir = nil
        let pendingCodes = PendingSignInCodes()
        let cred = UUID()
        let paster = Task {
            _ = await eventually { FileManager.default.fileExists(atPath: prodScript.path) }
            try? await Task.sleep(for: .milliseconds(50))
            await pendingCodes.insert("bad-code", credentialID: cred)
            _ = await eventually {
                ((try? String(contentsOf: attemptsFile, encoding: .utf8)) ?? "").contains("bad-code")
            }
            await pendingCodes.insert("good-code", credentialID: cred)
        }
        let prodWindow = SignInWindow(
            locator: ToolLocator(settings: prodSettings, timings: fastTimings),
            timings: fastTimings, pendingCodes: pendingCodes, log: quietLog)
        let ok = await prodWindow.waitForSignIn(
            terminalEntry, tool: LocatedTool(path: prodScript.path, version: "1.0"), accountFolder: nil,
            credentialID: cred, look: { FileManager.default.fileExists(atPath: signedInMarker.path) })
        await paster.value
        #expect(ok)
    }

    @Test("extractSignInURL strips CSI final bytes and OSC sequences, rejects HTTP, and preserves invalid character rejection")
    func signInURLExtractionAndANSIStripping() {
        let signIn = SignIn(
            arguments: [], opensBrowserItself: .yes, readsFromTerminal: .yes, urlHosts: ["accounts.google.com"])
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
