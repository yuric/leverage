import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageApp
@testable import LeverageKit

// Checks from docs/first-public-release.md that the app can prove on fakes:
// the recovery screens retry in place (Recovery and isolation), a newer
// workspace schema stops before sign-in (Withdrawal rehearsal), a cancelled
// native sign-in or registration can be retried, and every help, recovery
// and download link points at the public address the document names.

/// A Keychain stand-in whose first save cancels the signing-in task, as
/// closing the window or quitting mid-sign-in does; later saves succeed.
private final class CancelFirstSave: SessionStoring, @unchecked Sendable {
    let stored = FakeSessionStore()
    let cancelled = Locked(false)

    func load() throws -> String? { try stored.load() }
    func clear() throws { try stored.clear() }
    func save(_ token: String) throws {
        let first = cancelled.update { done -> Bool in
            defer { done = true }
            return !done
        }
        if first {
            withUnsafeCurrentTask { $0?.cancel() }
            throw CancellationError()
        }
        try stored.save(token)
    }
}

@MainActor
@Suite("First release: recovery screens retry in place")
struct FirstReleaseStartupRecoveryTests {
    @Test("a newer workspace schema stops before sign-in and the helper, and Check again resumes the same installation")
    func newerSchemaStopsBeforeSignIn() async {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        rig.runtime.fakeServer.afterStart.value = .newerWorkspaceSchema
        let model = rig.makeModel()
        await model.start()

        #expect(model.phase == .newerWorkspaceSchema)
        #expect(model.signIn == nil)
        #expect(model.screens == nil)
        #expect(rig.owner.calls.isEmpty)
        #expect(rig.runtime.fakeHelper.starts.value.isEmpty)

        rig.runtime.fakeServer.afterStart.value = .running(apiBaseURL: ShellFixtures.apiURL)
        await model.checkAgain()
        #expect(model.phase == .signIn)
        #expect(rig.runtime.fakeServer.startCount.value == 2)
    }

    @Test("Docker Desktop that did not start offers Check again, which starts the same server again")
    func dockerNotStartingThenCheckAgain() async {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        rig.runtime.fakeServer.afterStart.value = .dockerNotStarting
        let model = rig.makeModel()
        await model.start()
        #expect(model.phase == .dockerNotStarting)
        #expect(rig.owner.calls.isEmpty)

        rig.runtime.fakeServer.afterStart.value = .running(apiBaseURL: ShellFixtures.apiURL)
        await model.checkAgain()
        #expect(model.phase == .signIn)
        #expect(rig.runtime.fakeServer.startCount.value == 2)
    }

    @Test("the copy names Docker Desktop's own page, and the help and download links are the public ones")
    func publicLinks() {
        #expect(StartupView.dockerDesktopPage.absoluteString == "https://www.docker.com/products/docker-desktop/")
        #expect(ReleaseGate.downloadURL.absoluteString == "https://ageoflever.com/download/mac")
        #expect(ReleaseGate.helpURL.absoluteString == "https://ageoflever.com/help.html")
        #expect(HostedSessionClient.recoveryURL.absoluteString == "https://accounts.ageoflever.com/forgot-password")
        #expect(HostedSessionClient.signupURL.absoluteString == "https://accounts.ageoflever.com/signup")
        #expect(HostedSessionClient.privacyURL.absoluteString == "https://ageoflever.com/privacy.html")
        #expect(HostedSessionClient.termsURL.absoluteString == "https://ageoflever.com/terms.html")
    }
}

@MainActor
@Suite("First release: a cancelled native sign-in can be retried", .serialized)
final class FirstReleaseCancelledSignInTests {
    private var scope = UUID()
    private let host = "first-release-sign-in.test"
    private let user = #"{"id":"0d3c6a52-71f4-4c4b-8f1e-5b8a1f0e9c27","email_address":"owner@example.invalid","email_verified":true}"#
    nonisolated private static let grant = "lwg_" + String(repeating: "r", count: 43)
    private let localStore = FakeSessionStore()
    private let owner = FakeOwnerAPI()
    private var accountRequests: [StubURLProtocol.Recorded] { StubURLProtocol.requests(host: host, scope: scope) }

    private func model(_ replies: [StubURLProtocol.Answer], credentials: any SessionStoring) -> (AppModel, FakeAppRuntime) {
        scope = UUID()
        let session = StubURLProtocol.session(host: host, scope: scope, answers: replies)
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { request, _ in
            guard request.url?.path == "/v1/owner/hosted_session",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.grant)",
                  let key = request.value(forHTTPHeaderField: "Idempotency-Key")
            else { return .init(status: 401, json: "{}") }
            let outcome = ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: Date().addingTimeInterval(604_800))
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(outcome))
        }
        let client = HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!)
        let account = HostedAccountAccess(client: client, sessions: credentials, leases: localStore)
        let runtime = FakeAppRuntime(hostedAccount: account)
        owner.script {
            $0.systemHealth = { ShellFixtures.health() }
            $0.signOut = { key in .completed(.object([:]), key: key.value, command: .signOut) }
        }
        let app = AppModel(runtime: runtime, makeOwnerAPI: { [owner] _, _ in owner })
        return (app, runtime)
    }

    private var signedIn: StubURLProtocol.Answer { .init(status: 201, json: #"{"token":"synthetic-account","user":\#(user)}"#) }
    private var grantReply: StubURLProtocol.Answer { .init(status: 201, json: #"{"grant":"\#(Self.grant)"}"#) }

    @Test("a sign-in cancelled after the exchange revokes what it made, and the next attempt opens the board")
    func cancelledThenRetried() async throws {
        let credentials = CancelFirstSave()
        let (app, runtime) = model([signedIn, grantReply, .init(status: 204, json: ""), signedIn, grantReply],
                                   credentials: credentials)
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        let cancelled = Task { await form.submit() }
        await cancelled.value
        #expect(cancelled.isCancelled)
        #expect(app.phase == .signIn)
        #expect(credentials.stored.token.value == nil)
        #expect(runtime.fakeHelper.starts.value.isEmpty)

        let retry = try #require(app.signIn)
        retry.email = ShellFixtures.madeUpEmail
        retry.password = ShellFixtures.madeUpPassword
        await retry.submit()
        #expect(app.phase == .ready)
        #expect(credentials.stored.token.value == "synthetic-account")
        #expect(localStore.token.value != nil)
        #expect(accountRequests.map(\.method) == ["POST", "POST", "DELETE", "POST", "POST"])
        #expect(accountRequests.map { $0.url?.path } == ["/session", "/workspace_grants", "/session", "/session", "/workspace_grants"])
    }

    @Test("leaving Create an account before sending it registers nothing, and signing in still opens the board")
    func registrationAbandonedThenSignIn() async throws {
        let (app, _) = model([signedIn, grantReply], credentials: FakeSessionStore())
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        form.beginRegistration()
        #expect(form.mode == .hostedRegistration)
        form.returnToSignIn()
        #expect(form.mode == .hosted)
        #expect(form.password.isEmpty)
        form.password = ShellFixtures.madeUpPassword
        await form.submit()
        #expect(app.phase == .ready)
        #expect(accountRequests.map { $0.url?.path } == ["/session", "/workspace_grants"])
    }
}
