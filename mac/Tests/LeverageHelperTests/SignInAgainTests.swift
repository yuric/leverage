import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

/// Sign in again (plan HE-36, HM-25, PV-4, CL-19): the `open_sign_in`
/// request opens the provider's own sign-in, watches the status until it
/// says signed in, runs the verify checks, and gives the result back to the
/// request loop. Against the stand-ins.
@Suite("Sign in again", .timeLimit(.minutes(Patience.minutes(1))))
struct SignInAgainTests {
    private func request(_ provider: Provider, credential: UUID = UUID()) -> HelperRequest {
        helperRequest(.openSignIn, credential: credential, params: .init(provider: provider, credentialKind: .login))
    }

    private func signInAgain(
        _ rig: HelperRig, prober: any TestPrompting = StandInPrompt(), timings: HelperTimings = fastTimings,
        log: Log = quietLog
    ) -> SignInAgain {
        SignInAgain(api: rig.api, settings: rig.settings, timings: timings, prober: prober, log: log)
    }

    private let allPassed = [
        HelperCheckResult(check: .toolInstalled, passed: true),
        HelperCheckResult(check: .signedIn, passed: true),
        HelperCheckResult(check: .testPrompt, passed: true),
    ]

    /// The account's folder as an earlier add left it: there, and signed out.
    private func signedOutFolder(_ rig: HelperRig, _ provider: Provider, _ credential: UUID) throws -> URL? {
        ProviderCatalog.entry(for: provider.rawValue)?.accountFolderVariable.value == nil
            ? nil : try rig.folders.createFresh(for: credential)
    }

    @Test(
        "the provider's own sign-in is started, the status is watched, the checks run, and the result is finished",
        arguments: [Provider.claude, .codex, .grok])
    func signsInAndVerifies(provider: Provider) async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let folder = try signedOutFolder(rig, provider, credential)
        let captured = CapturedLog()
        let request = request(provider, credential: credential)

        let result = await signInAgain(rig, log: captured.log).run(request)

        #expect(result.outcome == .finished)
        #expect(result.checks == allPassed)
        #expect(result.toolVersion?.isEmpty == false)
        #expect(result.plan == nil && result.accountEmail == nil)
        let entry = try #require(ProviderCatalog.entry(for: provider.rawValue))
        let calls = try rig.tools.calls().filter { $0.tool == entry.toolName }
        #expect(calls.contains { $0.argv == entry.signIn.value.arguments })
        let states = rig.progress(of: request.id).filter { $0.check == .signedIn }.map(\.state)
        #expect(states.contains(.waitingForSignIn))
        #expect(states.last == .passed)
        #expect(rig.tools.isSignedIn(entry.toolName, accountFolder: folder))
        if let folder {
            // The account's own folder, never the Mac's one sign-in.
            #expect(!rig.tools.isSignedIn(entry.toolName))
            for call in calls where call.argv != ["--version"] {
                #expect(call.env[entry.accountFolderVariable.value!] == folder.path)
            }
        }
        // The status output names a made-up account; none of it leaves.
        #expect(!rig.everythingSent().contains(StandIns.statusEmail))
        #expect(!captured.text.contains(StandIns.statusEmail))
        #expect(!captured.text.contains(StandIns.statusOrganisation))
    }

    @Test("Gemini uses direct Google sign-in when supported and verifies the same isolated login")
    func geminiDirectSignIn() async throws {
        let rig = try HelperRig()
        var scenario = StandInScenario()
        let link = "https://accounts.google.com/o/oauth2/auth?state=made-up-state"
        scenario.agyLoginURL = link
        try rig.tools.write(scenario: scenario)
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        let codes = PendingSignInCodes()
        let captured = CapturedLog()
        let openedURLs = Locked<[URL]>([])
        let result = await SignInAgain(
            api: rig.api, settings: rig.settings, timings: fastTimings, prober: StandInPrompt(), log: captured.log,
            pendingSignInCodes: codes, openSignInURL: { url in
                openedURLs.update { $0.append(url) }
                await codes.insert("4/made-up-code", credentialID: credential)
                return true
            }
        ).run(request(.gemini, credential: credential))

        #expect(result.outcome == .finished)
        #expect(result.checks == allPassed)
        #expect(openedURLs.value.map(\.absoluteString) == [link])
        let calls = try rig.tools.calls().filter { $0.tool == "agy" }
        #expect(calls.filter { $0.argv == ["login", "--help"] }.count == 1)
        #expect(calls.filter { $0.argv == ["login", "--no-browser"] }.count == 1)
        #expect(!calls.contains { $0.argv == ["acp"] })
        #expect(calls.filter { $0.argv.first == "-p" }.count == 2)
        #expect(calls.filter { $0.argv != ["--version"] }.allSatisfy {
            $0.env["HOME"] == folder.path && $0.env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1"
        })
        #expect(rig.tools.isSignedIn("agy", accountFolder: folder))
        #expect(!rig.tools.isSignedIn("agy"))
        for secret in ["made-up-code", "made-up-state"] {
            #expect(!rig.everythingSent().contains(secret))
            #expect(!captured.text.contains(secret))
            #expect(!calls.contains { $0.argv.joined().contains(secret) })
        }
    }

    @Test("The local channel delivers a Gemini code to its login and a failed readiness check ends the attempt")
    func geminiDirectReadinessFailure() async throws {
        let rig = try HelperRig()
        var scenario = StandInScenario()
        scenario.agyLoginURL = "https://accounts.google.com/o/oauth2/auth?state=made-up-state"
        try rig.tools.write(scenario: scenario)
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        let runtime = HelperRuntime(
            api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog,
            prober: FixedPrompt(answer: false))
        let login = request(.gemini, credential: credential)
        let task = Task { await runtime.handle(login) }
        defer { task.cancel() }
        try #require(await eventually {
            (try? rig.tools.calls().contains { $0.argv == ["login", "--no-browser"] }) == true
        })
        let pipe = Pipe()
        var bytes = try LocalHelperMessage.signInCode(credentialID: credential, code: "4/made-up-code").encodeLine()
        bytes.append(0x0a)
        try pipe.fileHandleForWriting.write(contentsOf: bytes)
        try pipe.fileHandleForWriting.close()
        await LocalChannel(cleanup: runtime.cleanup, log: quietLog).run(input: pipe.fileHandleForReading)
        let result = await task.value
        #expect(result?.outcome == .failed)
        #expect(result?.checks.last == HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn))
        #expect(rig.tools.isSignedIn("agy", accountFolder: folder))
        #expect(try rig.tools.calls().filter { $0.argv == ["login", "--no-browser"] }.count == 1)
    }

    @Test("Gemini runs agy acp loopback login without local browser opening or code paste, and verifies")
    func geminiACPSignIn() async throws {
        let rig = try HelperRig()
        let request = request(.gemini)
        let credential = try #require(request.credentialID)
        let openedURLs = Locked<[URL]>([])

        let result = await SignInAgain(
            api: rig.api, settings: rig.settings, timings: fastTimings, prober: StandInPrompt(), log: quietLog,
            openSignInURL: { url in openedURLs.update { $0.append(url) }; return true }
        ).run(request)

        #expect(result.outcome == .finished)
        #expect(result.checks == allPassed)
        #expect(openedURLs.value.isEmpty)
        let calls = try rig.tools.calls().filter { $0.tool == "agy" }
        #expect(calls.filter { $0.argv == ["acp"] }.count == 1)
        #expect(calls.filter { $0.argv.first == "-p" }.count == 2)
        let folder = try #require(rig.folders.existing(for: credential))
        #expect(rig.tools.isSignedIn("agy", accountFolder: folder))
        #expect(!rig.tools.isSignedIn("agy"))
        #expect(calls.filter { $0.argv == ["acp"] }.allSatisfy {
            $0.env["HOME"] == folder.path && $0.env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1"
        })
    }

    @Test("Gemini Sign in again falls back to oauth-business when personal plans are disallowed")
    func geminiACPEnterpriseFallbackSignInAgain() async throws {
        let rig = try HelperRig()
        try rig.tools.write(scenario: StandInScenario(agyAcp: .init(personalIneligibleOnPrompt: true)))
        let result = await signInAgain(rig).run(request(.gemini))
        #expect(result.outcome == .finished)
        #expect(result.checks == allPassed)
        #expect(try rig.tools.calls().filter { $0.tool == "agy" && $0.argv == ["acp"] }.count == 2)
    }

    @Test("an account that is signed in already opens no sign-in, and the checks pass")
    func alreadySignedIn() async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        try rig.tools.signIn("claude", accountFolder: folder)

        let result = await signInAgain(rig).run(request(.claude, credential: credential))

        #expect(result.outcome == .finished)
        #expect(result.checks == allPassed)
        #expect(try rig.tools.calls().filter { $0.argv == ["auth", "login"] }.isEmpty)
    }

    @Test("a sign-in that never comes fails the sign-in check when the wait ends")
    func neverSignedIn() async throws {
        let rig = try HelperRig()
        try rig.tools.write(scenario: StandInScenario(agyAcp: .init(neverAnswersAuthenticate: true)))
        var timings = fastTimings
        timings.waitAtMost = .milliseconds(600)
        let request = request(.gemini)

        let result = await signInAgain(rig, timings: timings).run(request)

        #expect(result.outcome == .failed)
        #expect(result.checks.last == HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn))
        #expect(rig.progress(of: request.id).last
            == HelperCheckProgress(check: .signedIn, state: .failed, failure: .notSignedIn))
    }

    @Test("a test prompt that gets no answer fails with no_answer, and the account's folder is kept")
    func noAnswerKeepsTheFolder() async throws {
        let rig = try HelperRig()
        let credential = UUID()
        _ = try rig.folders.createFresh(for: credential)

        let result = await signInAgain(rig, prober: FixedPrompt(answer: false)).run(request(.claude, credential: credential))

        #expect(result.outcome == .failed)
        #expect(result.checks.last == HelperCheckResult(check: .testPrompt, passed: false, failure: .noAnswer))
        #expect(result.checks.contains(HelperCheckResult(check: .signedIn, passed: true)))
        #expect(rig.folders.existing(for: credential) != nil)
    }

    @Test("a login whose folder is gone gets a new one, and is signed in there, never to the Mac's sign-in")
    func missingFolderIsMadeAgain() async throws {
        let rig = try HelperRig()
        let credential = UUID()

        let result = await signInAgain(rig).run(request(.codex, credential: credential))

        #expect(result.outcome == .finished)
        let folder = try #require(rig.folders.existing(for: credential))
        #expect(rig.tools.isSignedIn("codex", accountFolder: folder))
        #expect(!rig.tools.isSignedIn("codex"))
    }

    @Test("a tool that is not installed fails at once, naming what would be installed; nothing waits")
    func missingToolFailsAtOnce() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let credential = UUID()
        _ = try rig.folders.createFresh(for: credential)
        let request = request(.claude, credential: credential)

        let result = await signInAgain(rig).run(request)

        #expect(result.outcome == .failed)
        #expect(result.checks == [HelperCheckResult(check: .toolInstalled, passed: false, failure: .notInstalled)])
        #expect(!rig.progress(of: request.id).contains { $0.state == .waitingForInstall })
        #expect(rig.folders.existing(for: credential) != nil)
    }

    @Test("a request with no credential or no provider fails")
    func incompleteRequestFails() async throws {
        let rig = try HelperRig()

        let noCredential = await signInAgain(rig).run(
            helperRequest(.openSignIn, params: .init(provider: .claude, credentialKind: .login)))
        let noProvider = await signInAgain(rig).run(helperRequest(.openSignIn, credential: UUID()))

        #expect(noCredential.outcome == .failed)
        #expect(noProvider.outcome == .failed)
        #expect(try rig.tools.calls().filter { $0.argv == ["auth", "login"] }.isEmpty)
    }
}
