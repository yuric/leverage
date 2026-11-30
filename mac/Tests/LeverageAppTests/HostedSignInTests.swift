import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageApp
@testable import LeverageKit

private final class CancelOnSave: SessionStoring {
    func load() throws -> String? { nil }
    func clear() throws {}
    func save(_ token: String) throws {
        withUnsafeCurrentTask { $0?.cancel() }
        throw CancellationError()
    }
}

@MainActor
@Suite("Hosted sign-in on the Mac", .serialized)
struct HostedSignInTests {
    private let host = "hosted-account-flow.test"
    private let user = #"{"id":"5b9144b7-3c5f-4425-90e9-11bf3c65521a","email_address":"owner@example.invalid","email_verified":true}"#
    nonisolated private static let grant = "lwg_" + String(repeating: "w", count: 43)
    private var grantReply: StubURLProtocol.Answer {
        .init(status: 201, json: #"{"grant":"\#(Self.grant)"}"#)
    }
    private let localStore = FakeSessionStore()
    private let accountStore = FakeSessionStore()
    private let owner = FakeOwnerAPI()

    private func model(
        _ replies: [StubURLProtocol.Answer], localStatus: Int = 200, interval: Duration = .seconds(900),
        networkChanges: @escaping @Sendable () -> AsyncStream<Bool> = { AsyncStream { $0.finish() } },
        credentialStore: (any SessionStoring)? = nil, leaseStore: (any SessionStoring)? = nil
    ) -> (AppModel, FakeAppRuntime) {
        let session = StubURLProtocol.session(host: host, answers: replies)
        _ = StubURLProtocol.session(host: "127.0.0.1") { request, body in
            #expect(request.url?.path == "/v1/owner/hosted_session")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.grant)")
            #expect(body == nil || body?.isEmpty == true)
            guard localStatus == 200, let key = request.value(forHTTPHeaderField: "Idempotency-Key") else {
                return .init(status: localStatus, json: "{}")
            }
            let outcome = ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: Date().addingTimeInterval(604_800))
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(outcome))
        }
        let client = HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!)
        let runtime = FakeAppRuntime(hostedAccount: HostedAccountAccess(client: client, sessions: credentialStore ?? accountStore, leases: leaseStore ?? localStore))
        runtime.fakeSessions.token.value = "old-development-session"
        owner.script {
            $0.systemHealth = { ShellFixtures.health() }
            $0.signOut = { key in .completed(nil, key: key.value, command: .signOut) }
        }
        let app = AppModel(runtime: runtime, makeOwnerAPI: { _, token in
            #expect(token == ShellFixtures.madeUpSessionToken)
            return owner
        }, hostedCheckInterval: interval, networkChanges: networkChanges)
        return (app, runtime)
    }

    @Test("new install sends only the one-time grant to loopback and locks both sessions on sign-out")
    func nativeSignIn() async throws {
        let (app, runtime) = model([
            .init(status: 201, json: #"{"token":"synthetic-account","user":\#(user)}"#),
            grantReply, .init(status: 204, json: ""),
        ])
        await app.launch()
        let form = try #require(app.signIn)
        #expect(form.mode == .hosted)
        #expect(owner.calls.isEmpty)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        await form.submit()
        #expect(app.phase == .ready)
        #expect(accountStore.token.value == "synthetic-account")
        #expect(runtime.fakeSessions.token.value == "old-development-session")
        await app.signOut()
        #expect(app.phase == .signIn)
        #expect(accountStore.token.value == nil)
        #expect(localStore.token.value == nil)
        #expect(owner.calls.map(\.operation) == [.signOutOwner])
        let sent = StubURLProtocol.requests(host: host)
        #expect(sent.map(\.method) == ["POST", "POST", "DELETE"])
        #expect(sent.map { $0.url?.path } == ["/session", "/workspace_grants", "/session"])
        #expect(sent.map { $0.header("Authorization") } == [nil, "Bearer synthetic-account", "Bearer synthetic-account"])

    }

    @Test("a Keychain failure after exchange revokes the delivered bearer and keeps failed cleanup pending")
    func failedCredentialSave() async throws {
        let (app, runtime) = model([
            .init(status: 201, json: #"{"token":"synthetic-account","user":\#(user)}"#),
            grantReply, .init(status: 204, json: ""),
        ])
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        enum StoreFailure: Error { case unavailable }
        accountStore.failure.value = StoreFailure.unavailable
        owner.script { $0.signOut = { _ in throw URLError(.cannotConnectToHost) } }
        await form.submit()

        #expect(app.phase == .signIn)
        #expect(runtime.fakeHelper.starts.value.isEmpty)
        #expect(owner.calls.map(\.operation) == [.signOutOwner])
        #expect(localStore.token.value != nil)
        #expect(StubURLProtocol.requests(host: host).map(\.method) == ["POST", "POST", "DELETE"])

        accountStore.failure.value = nil
        let (next, _) = model([.failure(.notConnectedToInternet)])
        await next.launch()
        #expect(next.phase == .signIn)
        #expect(localStore.token.value == nil)
        #expect(owner.calls.map(\.operation) == [.signOutOwner, .signOutOwner])
    }

    @Test("cancelling either Keychain write after exchange still revokes both credentials", arguments: [false, true])
    func cancelledAfterExchange(failLeaseWrite: Bool) async throws {
        let (app, runtime) = model([
            .init(status: 201, json: #"{"token":"synthetic-account","user":\#(user)}"#),
            grantReply, .init(status: 204, json: ""),
        ], credentialStore: failLeaseWrite ? nil : CancelOnSave(), leaseStore: failLeaseWrite ? CancelOnSave() : nil)
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        owner.script { $0.signOut = { key in
            try Task.checkCancellation()
            return .completed(nil, key: key.value, command: .signOut)
        } }
        let submission = Task { await form.submit() }
        await submission.value
        #expect(submission.isCancelled)
        #expect(accountStore.token.value == nil)
        #expect(app.phase == .signIn)
        #expect(runtime.fakeHelper.starts.value.isEmpty)
        #expect(owner.calls.map(\.operation) == [.signOutOwner])
        #expect(localStore.token.value == nil)
        #expect(StubURLProtocol.requests(host: host).map(\.method) == ["POST", "POST", "DELETE"])
    }

    @Test("relaunch validates the hosted session, restores the workspace, and locks when the account is disabled")
    func relaunchAndRevocation() async {
        accountStore.token.value = "synthetic-account"
        let (app, _) = model([
            .init(status: 200, json: #"{"user":\#(user)}"#),
            grantReply, .init(status: 401, json: "{}"),
        ], interval: .milliseconds(10))
        await app.launch()
        #expect(app.phase == .ready)
        #expect(await ShellFixtures.eventually { app.phase == .signIn })
        #expect(app.signIn?.failure == .hostedRejected)
        #expect(accountStore.token.value == nil)
        #expect(StubURLProtocol.requests(host: host).map(\.method) == ["GET", "POST", "GET"])
        #expect(await ShellFixtures.eventually { owner.calls.map(\.operation) == [.signOutOwner] })
    }

    @Test("offline launch uses the cached local session and reconnect renews it without replacing the open board")
    func offlineRelaunchAndReconnect() async throws {
        accountStore.token.value = "synthetic-account"
        let (first, _) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply])
        await first.launch()
        #expect(first.phase == .ready)
        await first.prepareToQuit()

        let network = AsyncStream<Bool>.makeStream()
        let (second, _) = model([.failure(.notConnectedToInternet),
            .init(status: 200, json: #"{"user":\#(user)}"#), grantReply], networkChanges: { network.stream })
        await second.launch()
        #expect(second.phase == .ready)
        #expect(second.offlineDeadline != nil)
        #expect(owner.calls.contains { $0.operation == .getSystemHealth })
        let board = try #require(second.screens)
        network.continuation.yield(false)
        network.continuation.yield(true)
        #expect(await ShellFixtures.eventually { second.offlineDeadline == nil })
        #expect(second.screens === board)
        let exchange = try #require(StubURLProtocol.requests(host: "127.0.0.1").last)
        #expect(exchange.header("X-Leverage-Owner-Session") == ShellFixtures.madeUpSessionToken)
        #expect(StubURLProtocol.requests(host: host).allSatisfy { $0.header("X-Leverage-Owner-Session") == nil })
        network.continuation.finish()
        await second.prepareToQuit()
    }

    @Test("cold-launch rejection revokes the cached workspace bearer and retries a failed local sign-out on restart")
    func coldRevocation() async {
        accountStore.token.value = "synthetic-account"
        let (first, _) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply])
        await first.launch()
        await first.prepareToQuit()

        let (locked, runtime) = model([.init(status: 401, json: "{}")])
        owner.script { $0.signOut = { _ in throw URLError(.cannotConnectToHost) } }
        await locked.launch()
        #expect(locked.phase == .signIn)
        #expect(accountStore.token.value == nil)
        #expect(localStore.token.value != nil)
        #expect(owner.calls.contains { $0.operation == .signOutOwner })
        #expect(runtime.fakeHelper.stopCount.value >= 1)

        let (again, _) = model([.failure(.notConnectedToInternet)])
        await again.launch()
        #expect(again.phase == .signIn)
        #expect(StubURLProtocol.requests(host: host).isEmpty)
        #expect(localStore.token.value == nil)
    }

    @Test("offline launch remains locked when the local server rejects the cached bearer")
    func localRejectionOffline() async {
        accountStore.token.value = "synthetic-account"
        let (first, _) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply])
        await first.launch()
        await first.prepareToQuit()
        let (second, runtime) = model([.failure(.notConnectedToInternet)])
        owner.script { $0.systemHealth = { throw ShellFixtures.unauthenticated() } }
        await second.launch()
        #expect(second.phase == .signIn)
        #expect(localStore.token.value == nil)
        #expect(runtime.fakeHelper.starts.value.isEmpty)
    }

    @Test("losing the workspace reply obtains a fresh grant and a fresh idempotency key")
    func lostExchangeReply() async throws {
        let secondGrant = "lwg_" + String(repeating: "z", count: 43)
        let session = StubURLProtocol.session(host: host, answers: [
            grantReply, .init(status: 201, json: #"{"grant":"\#(secondGrant)"}"#),
        ])
        let count = Locked(0)
        _ = StubURLProtocol.session(host: "127.0.0.1") { request, _ in
            if count.update({ $0 += 1; return $0 }) == 1 { return .failure(.networkConnectionLost) }
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(
                ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: Date().addingTimeInterval(604_800))))
        }
        let client = HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!)
        #expect(try await client.exchange("synthetic-account", at: ShellFixtures.apiURL).sessionToken == ShellFixtures.madeUpSessionToken)
        let remote = StubURLProtocol.requests(host: host)
        #expect(remote.map { $0.url?.path } == ["/workspace_grants", "/workspace_grants"])
        let local = StubURLProtocol.requests(host: "127.0.0.1")
        #expect(local.map { $0.header("Authorization") } == ["Bearer \(Self.grant)", "Bearer \(secondGrant)"])
        #expect(Set(local.compactMap { $0.header("Idempotency-Key") }).count == 2)
    }

    @Test("a different verified account cannot open the workspace or trigger development setup")
    func wrongOwner() async {
        accountStore.token.value = "synthetic-account"
        let (app, runtime) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply], localStatus: 403)
        await app.launch()
        #expect(app.signIn?.mode == .hosted)
        #expect(app.signIn?.failure == .wrongOwner)
        #expect(runtime.fakeHelper.starts.value.isEmpty)
        #expect(owner.calls.isEmpty)
    }
}
