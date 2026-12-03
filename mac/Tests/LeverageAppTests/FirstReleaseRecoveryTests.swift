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

/// An account service that takes a request and never answers it, without
/// holding the thread that loads every stand-in's requests.
private final class NoReplyURLProtocol: URLProtocol {
    static let started = Locked<[String]>([])

    static func session() -> URLSession {
        started.value = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NoReplyURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.started.update { $0.append(request.url?.path ?? "") } }
    override func stopLoading() {}
}

/// The account service and the local API's grant redemption, shared by every
/// launch of one test. The first `POST /session` waits until the test lets
/// it go, as a slow account service does. Each `POST /workspace_grants`
/// issues a grant of its own, and the local API accepts each grant once.
private final class AccountServiceStandIn: @unchecked Sendable {
    let arrived = Locked(false)
    let signIns = Locked(0)
    let issued = Locked<[String]>([])
    let redeemed = Locked<[String]>([])
    private let gate = DispatchSemaphore(value: 0)
    private let user: String

    init(user: String) { self.user = user }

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
            let grant = issued.update { grants -> String in
                let grant = "lwg_" + String(repeating: "r", count: 41) + String(format: "%02d", grants.count + 1)
                grants.append(grant)
                return grant
            }
            return .init(status: 201, json: #"{"grant":"\#(grant)"}"#)
        case ("GET", "/session"): return .init(status: 200, json: #"{"user":\#(user)}"#)
        default: return .init(status: 204, json: "")
        }
    }

    /// The local API's hosted-session exchange: a grant issued here and not yet used.
    func redeem(_ request: URLRequest, _: Data?) -> StubURLProtocol.Answer {
        guard request.url?.path == "/v1/owner/hosted_session",
              let grant = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: ""),
              let key = request.value(forHTTPHeaderField: "Idempotency-Key"),
              issued.value.contains(grant), !redeemed.value.contains(grant)
        else { return .init(status: 401, json: #"{"error":{"code":"unauthenticated","message":"Sign in"}}"#) }
        redeemed.update { $0.append(grant) }
        let outcome = ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: Date().addingTimeInterval(604_800))
        return .init(status: 200, body: try! LeverageJSON.encoder().encode(outcome))
    }
}

/// The window and quit lifecycle around a native sign-in. Closing the
/// window keeps the app and its agents (PK-8), so a sign-in sent before the
/// window closed may finish in the background by design. Quitting stops the
/// agents: AppDelegate lets AppKit end the process as soon as
/// `prepareToQuit()` returns, so a sign-in still waiting then either never
/// hears back (the process is gone) or, if its reply comes first, must not
/// start agents. Either way the next launch must reach the board.
@MainActor
@Suite("First release: a native sign-in interrupted by quitting", .serialized)
final class FirstReleaseInterruptedSignInTests {
    private var scope = UUID()
    private let host = "first-release-sign-in.test"
    private let user = #"{"id":"0d3c6a52-71f4-4c4b-8f1e-5b8a1f0e9c27","email_address":"owner@example.invalid","email_verified":true}"#
    private let accountStore = FakeSessionStore()
    private let localStore = FakeSessionStore()
    private let owner = FakeOwnerAPI()
    private var accountRequests: [StubURLProtocol.Recorded] { StubURLProtocol.requests(host: host, scope: scope) }

    /// One launch of the app over the same Keychain stand-ins, as a relaunch is.
    private func launchModel(_ service: AccountServiceStandIn, accountSession: URLSession? = nil) -> (AppModel, FakeAppRuntime) {
        let session = accountSession ?? StubURLProtocol.session(host: host, scope: scope, respond: service.respond)
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope, respond: service.redeem)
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

    /// Starts Sign in as the button does (an untracked task) and waits until
    /// the account service holds it.
    private func startHeldSignIn(_ app: AppModel, _ service: AccountServiceStandIn) async throws -> Task<Void, Never> {
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        let submission = Task { await form.submit() }
        #expect(await ShellFixtures.eventually { service.arrived.value })
        return submission
    }

    @Test("the process ending at quit leaves no usable credential, and a fresh sign-in on the next launch opens the board")
    func processEndsDuringSignIn() async throws {
        scope = UUID()
        let service = AccountServiceStandIn(user: user)
        service.release()
        // This launch's account service never answers, as a process that ends first never hears back.
        let (app, runtime) = launchModel(service, accountSession: NoReplyURLProtocol.session())
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        let abandoned = Task { await form.submit() }
        #expect(await ShellFixtures.eventually { NoReplyURLProtocol.started.value == ["/session"] })
        await app.prepareToQuit()
        // AppKit ends the process here: the held reply never reaches this launch.
        #expect(try accountStore.load() == nil)
        #expect(try localStore.load() == nil)
        #expect(runtime.fakeHelper.starts.value.isEmpty)

        let (next, nextRuntime) = launchModel(service)
        await next.launch()
        #expect(next.phase == .signIn, "nothing from the interrupted attempt opens the workspace")
        let retry = try #require(next.signIn)
        retry.email = ShellFixtures.madeUpEmail
        retry.password = ShellFixtures.madeUpPassword
        await retry.submit()
        #expect(next.phase == .ready)
        #expect(next.offlineDeadline == nil)
        // The only account session the service issued, to the second launch's sign-in.
        #expect(service.signIns.value == 1)
        #expect(try accountStore.load() == "account-1")
        #expect(service.issued.value.count == 1)
        #expect(service.redeemed.value == service.issued.value)
        #expect(await ShellFixtures.eventually { nextRuntime.fakeHelper.starts.value.count == 1 })

        // The abandoned task belonged to the ended process.
        abandoned.cancel()
    }

    @Test("a reply that beats the quit starts no agents, and the next launch opens the board on a new grant")
    func quitDuringSignIn() async throws {
        scope = UUID()
        let service = AccountServiceStandIn(user: user)
        let (app, runtime) = launchModel(service)
        let submission = try await startHeldSignIn(app, service)

        await app.prepareToQuit()
        service.release()
        await submission.value
        try await Task.sleep(for: .milliseconds(200))
        #expect(runtime.fakeHelper.starts.value.isEmpty, "no agents start once quitting began (PK-8)")

        let (next, nextRuntime) = launchModel(service)
        await next.launch()
        // That sign-in finished, so its account session was kept: the next
        // launch validates it and opens the board on a grant of its own.
        #expect(next.phase == .ready)
        #expect(next.offlineDeadline == nil)
        #expect(service.signIns.value == 1)
        #expect(service.issued.value.count == 2)
        #expect(service.redeemed.value == service.issued.value, "the second grant was the one redeemed at relaunch")
        #expect(await ShellFixtures.eventually { nextRuntime.fakeHelper.starts.value.count == 1 })
    }

    @Test("leaving Create an account before sending it registers nothing, and signing in still opens the board")
    func registrationAbandonedThenSignIn() async throws {
        scope = UUID()
        let service = AccountServiceStandIn(user: user)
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
