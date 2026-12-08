import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageApp
@testable import LeverageKit

@MainActor
@Suite("Device token at hosted sign-in", .serialized)
final class HostedDeviceTokenSignInTests {
    private var scope = UUID()
    private let host = "device-token-flow.test"
    private let user = #"{"id":"5b9144b7-3c5f-4425-90e9-11bf3c65521a","email_address":"owner@example.invalid","email_verified":true}"#
    nonisolated private static let grant = "lwg_" + String(repeating: "t", count: 43)
    private let localStore = FakeSessionStore()
    private let accountStore = FakeSessionStore()
    private let deviceStore = FakeSessionStore()
    private let owner = FakeOwnerAPI()

    private func signIn(reply: String) async throws -> [String: [String: String]] {
        scope = UUID()
        let session = StubURLProtocol.session(host: host, scope: scope, answers: [
            .init(status: 201, json: reply), .init(status: 201, json: #"{"grant":"\#(Self.grant)"}"#),
        ])
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { request, _ in
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            let outcome = ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: Date().addingTimeInterval(604_800))
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(outcome))
        }
        let client = HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!)
        let account = HostedAccountAccess(client: client, sessions: accountStore, leases: localStore, deviceTokens: deviceStore)
        owner.script { $0.systemHealth = { ShellFixtures.health() } }
        let app = AppModel(runtime: FakeAppRuntime(hostedAccount: account), makeOwnerAPI: { [owner] _, _ in owner },
                           networkChanges: { AsyncStream { $0.finish() } })
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        await form.submit()
        #expect(app.phase == .ready)
        let sent = StubURLProtocol.requests(host: host, scope: scope)
        return try JSONDecoder().decode([String: [String: String]].self, from: #require(sent.first?.body))
    }

    @Test("with no device token stored, sign-in sends none and saves the one returned")
    func firstSignIn() async throws {
        let body = try await signIn(reply: #"{"token":"synthetic-account","user":\#(user),"device_token":"made-up-first"}"#)
        #expect(body["session"]?["device_token"] == nil)
        #expect(deviceStore.token.value == "made-up-first")
    }

    @Test("sign-in sends the stored device token and replaces it with the one returned")
    func replaced() async throws {
        deviceStore.token.value = "made-up-earlier"
        let body = try await signIn(reply: #"{"token":"synthetic-account","user":\#(user),"device_token":"made-up-next"}"#)
        #expect(body["session"]?["device_token"] == "made-up-earlier")
        #expect(deviceStore.token.value == "made-up-next")
    }

    @Test("a reply without a device token leaves the stored one")
    func replyWithout() async throws {
        deviceStore.token.value = "made-up-earlier"
        _ = try await signIn(reply: #"{"token":"synthetic-account","user":\#(user)}"#)
        #expect(deviceStore.token.value == "made-up-earlier")
    }

    @Test("a device token store that fails to read or write does not fail sign-in")
    func storeFailures() async throws {
        deviceStore.failure.value = CocoaError(.fileReadUnknown)
        let body = try await signIn(reply: #"{"token":"synthetic-account","user":\#(user),"device_token":"made-up-next"}"#)
        #expect(body["session"]?["device_token"] == nil)
        #expect(accountStore.token.value == "synthetic-account")
    }

    @Test("a sign-in refused as the wrong workspace owner preserves the stored device token")
    func wrongOwnerPreservesStoredToken() async throws {
        deviceStore.token.value = "made-up-owner-token"
        scope = UUID()
        let session = StubURLProtocol.session(host: host, scope: scope, answers: [
            .init(status: 201, json: #"{"token":"other-account","user":\#(user),"device_token":"made-up-other-token"}"#),
            .init(status: 201, json: #"{"grant":"\#(Self.grant)"}"#),
            .init(status: 204, json: ""),
        ])
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { _, _ in
            .init(status: 403, json: #"{"error":{"code":"forbidden","message":"wrong owner"}}"#)
        }
        let client = HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!)
        let account = HostedAccountAccess(client: client, sessions: accountStore, leases: localStore, deviceTokens: deviceStore)
        owner.script { $0.systemHealth = { ShellFixtures.health() } }
        let app = AppModel(runtime: FakeAppRuntime(hostedAccount: account), makeOwnerAPI: { [owner] _, _ in owner },
                           networkChanges: { AsyncStream { $0.finish() } })
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        await form.submit()
        #expect(form.failure == .wrongOwner)
        #expect(app.phase == .signIn)
        #expect(deviceStore.token.value == "made-up-owner-token")
    }
}
