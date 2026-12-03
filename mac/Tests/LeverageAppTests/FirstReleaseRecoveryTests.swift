import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageApp
@testable import LeverageKit

// Checks from docs/first-public-release.md that the app can prove on fakes:
// the recovery screens retry in place (Recovery and isolation), a newer
// workspace schema stops before sign-in (Withdrawal rehearsal), a native
// sign-in interrupted by quitting starts no agents and the next launch
// opens the board, and every help, recovery and download link points at
// the public address the document names.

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

/// Holds the first `POST /session` until the test lets it go, as a slow
/// account service does, and answers every other account call at once.
private final class SlowFirstSignIn: @unchecked Sendable {
    let arrived = Locked(false)
    let signIns = Locked(0)
    let grants = Locked(0)
    private let gate = DispatchSemaphore(value: 0)
    private let user: String
    private let grant: String

    init(user: String, grant: String) {
        self.user = user
        self.grant = grant
    }

    func release() { gate.signal() }

    func respond(_ request: URLRequest, _: Data?) -> StubURLProtocol.Answer {
        switch (request.httpMethod, request.url?.path) {
        case ("POST", "/session"):
            let attempt = signIns.update { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                arrived.value = true
                _ = gate.wait(timeout: .now() + 60)
            }
            return .init(status: 201, json: #"{"token":"account-\#(attempt)","user":\#(user)}"#)
        case ("POST", "/workspace_grants"):
            grants.update { $0 += 1 }
            return .init(status: 201, json: #"{"grant":"\#(grant)"}"#)
        case ("GET", "/session"): return .init(status: 200, json: #"{"user":\#(user)}"#)
        default: return .init(status: 204, json: "")
        }
    }
}

/// The window and quit lifecycle around a native sign-in. Closing the
/// window keeps the app and its agents (PK-8), so a sign-in sent before the
/// window closed may finish in the background by design; quitting stops the
/// agents, so a sign-in still in flight when the owner quits must not start
/// them, and the next launch must still reach the board.
@MainActor
@Suite("First release: a native sign-in interrupted by quitting", .serialized)
final class FirstReleaseInterruptedSignInTests {
    private var scope = UUID()
    private let host = "first-release-sign-in.test"
    private let user = #"{"id":"0d3c6a52-71f4-4c4b-8f1e-5b8a1f0e9c27","email_address":"owner@example.invalid","email_verified":true}"#
    nonisolated private static let grant = "lwg_" + String(repeating: "r", count: 43)
    private let accountStore = FakeSessionStore()
    private let localStore = FakeSessionStore()
    private let owner = FakeOwnerAPI()
    private var accountRequests: [StubURLProtocol.Recorded] { StubURLProtocol.requests(host: host, scope: scope) }

    /// One launch of the app over the same Keychain stand-ins, as a relaunch is.
    private func launchModel(_ service: SlowFirstSignIn) -> (AppModel, FakeAppRuntime) {
        let session = StubURLProtocol.session(host: host, scope: scope, respond: service.respond)
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { request, _ in
            guard request.url?.path == "/v1/owner/hosted_session",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.grant)",
                  let key = request.value(forHTTPHeaderField: "Idempotency-Key")
            else { return .init(status: 401, json: "{}") }
            let outcome = ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: Date().addingTimeInterval(604_800))
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(outcome))
        }
        let client = HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!)
        let account = HostedAccountAccess(client: client, sessions: accountStore, leases: localStore)
        let runtime = FakeAppRuntime(hostedAccount: account)
        owner.script {
            $0.systemHealth = { ShellFixtures.health() }
            $0.signOut = { key in .completed(.object([:]), key: key.value, command: .signOut) }
        }
        let app = AppModel(runtime: runtime, makeOwnerAPI: { [owner] _, _ in owner })
        return (app, runtime)
    }

    @Test("quitting while the sign-in waits on the account service starts no agents, and the next launch opens the board")
    func quitDuringSignIn() async throws {
        scope = UUID()
        let service = SlowFirstSignIn(user: user, grant: Self.grant)
        let (app, runtime) = launchModel(service)
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        // As the Sign in button does: an untracked task.
        let submission = Task { await form.submit() }
        #expect(await ShellFixtures.eventually { service.arrived.value })

        await app.prepareToQuit()
        service.release()
        await submission.value
        try await Task.sleep(for: .milliseconds(200))
        #expect(runtime.fakeHelper.starts.value.isEmpty, "no agents start once quitting began (PK-8)")

        let (next, nextRuntime) = launchModel(service)
        await next.launch()
        // The sign-in finished while quitting, so its account session was kept:
        // the next launch validates it and opens the board without asking again.
        #expect(next.phase == .ready)
        #expect(service.signIns.value == 1)
        #expect(await ShellFixtures.eventually { nextRuntime.fakeHelper.starts.value.count == 1 })
        #expect(service.grants.value == 2, "the next launch opens the workspace on a fresh grant")
    }

    @Test("leaving Create an account before sending it registers nothing, and signing in still opens the board")
    func registrationAbandonedThenSignIn() async throws {
        scope = UUID()
        let service = SlowFirstSignIn(user: user, grant: Self.grant)
        service.release()
        let (app, _) = launchModel(service)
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
