import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit

@MainActor
@Suite("Deleting the hosted account on the Mac")
struct HostedAccountDeletionTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let token = "made-up-local-session"
    private let accountStore = FakeSessionStore()
    private let localStore = FakeSessionStore()

    private let deviceStore = FakeSessionStore()

    private func access(answer: StubURLProtocol.Answer) throws -> (HostedAccountAccess, String) {
        let host = "account-deletion-\(UUID()).test"
        let lease = HostedWorkspaceLease(accountID: UUID(), localToken: token, validatedAt: start,
            expiresAt: start.addingTimeInterval(604_800), lastSeen: start, hostedSession: "made-up-account-session")
        try localStore.save(String(decoding: JSONEncoder().encode(lease), as: UTF8.self))
        try accountStore.save("made-up-account-session")
        let session = StubURLProtocol.session(host: host, answer: answer)
        let account = HostedAccountAccess(
            client: .init(session: session, accountEndpoint: URL(string: "https://\(host)/session")!),
            sessions: accountStore, leases: localStore, now: { [start] in start }, elapsed: { 0 },
            deviceTokens: deviceStore)
        account.opened(lease, onEnding: {})
        return (account, host)
    }

    @Test("a deleted account forgets the Keychain session and revokes this Mac's offline access")
    func deleted() async throws {
        let (account, host) = try access(answer: .init(status: 204, json: ""))
        try await account.deleteAccount(password: "made-up")
        #expect(accountStore.token.value == nil)
        #expect(throws: HostedSessionError.onlineRequired) {
            _ = try account.checkpoint(HostedWorkspaceLease(accountID: UUID(), localToken: token,
                validatedAt: start, expiresAt: start, lastSeen: start))
        }
        var revoked: [String] = []
        try await account.finishRevocation { revoked.append($0) }
        #expect(revoked == [token])
        #expect(localStore.token.value == nil)
        #expect(StubURLProtocol.requests(host: host).map { $0.url?.path } == ["/account_deletion"])
    }

    @Test("a deleted account sends this Mac's device token and then forgets it")
    func deviceTokenOnDeletion() async throws {
        let (account, host) = try access(answer: .init(status: 204, json: ""))
        try deviceStore.save("made-up-device")
        try await account.deleteAccount(password: "made-up")
        let body = try JSONDecoder().decode([String: [String: String]].self,
            from: #require(StubURLProtocol.requests(host: host).first?.body))
        #expect(body["account_deletion"]?["device_token"] == "made-up-device")
        #expect(deviceStore.token.value == nil)
    }

    @Test("a refused deletion keeps the device token, and none stored sends none")
    func deviceTokenKeptOnRefusal() async throws {
        let (account, host) = try access(answer: .init(status: 403, json: #"{"error":"Check your password."}"#))
        await #expect(throws: (any Error).self) { try await account.deleteAccount(password: "made-up") }
        let body = try JSONDecoder().decode([String: [String: String]].self,
            from: #require(StubURLProtocol.requests(host: host).first?.body))
        #expect(body["account_deletion"]?["device_token"] == nil)
        try deviceStore.save("made-up-device")
        await #expect(throws: (any Error).self) { try await account.deleteAccount(password: "made-up") }
        #expect(deviceStore.token.value == "made-up-device")
    }

    @Test("an ended hosted session also locks this Mac, and the account is not reported deleted")
    func sessionEnded() async throws {
        let (account, _) = try access(answer: .init(status: 401, json: #"{"error":"Sign in to Leverage again."}"#))
        await #expect(throws: HostedSessionError.rejected) { try await account.deleteAccount(password: "made-up") }
        #expect(accountStore.token.value == nil)
        var revoked: [String] = []
        try await account.finishRevocation { revoked.append($0) }
        #expect(revoked == [token])
    }

    @Test("a wrong password, a rate limit or an outage keeps every credential", arguments: [
        StubURLProtocol.Answer(status: 403, json: #"{"error":"Check your password."}"#),
        StubURLProtocol.Answer(status: 429, json: #"{"error":"Too many requests. Try again in 15 minutes."}"#),
        StubURLProtocol.Answer.failure(.notConnectedToInternet),
    ])
    func refused(answer: StubURLProtocol.Answer) async throws {
        let (account, _) = try access(answer: answer)
        let lease = try #require(localStore.token.value)
        await #expect(throws: (any Error).self) { try await account.deleteAccount(password: "made-up") }
        #expect(accountStore.token.value == "made-up-account-session")
        #expect(localStore.token.value == lease)
        var revoked: [String] = []
        try await account.finishRevocation { revoked.append($0) }
        #expect(revoked.isEmpty)
    }

    @Test("a subscription Stripe still bills refuses the deletion with its own error and keeps every credential")
    func subscriptionRunning() async throws {
        let (account, _) = try access(answer: .init(status: 409,
            json: #"{"error":"Your Leverage subscription is still running.","code":"subscription_running"}"#))
        let lease = try #require(localStore.token.value)
        await #expect(throws: HostedSessionError.subscriptionRunning(
            message: "Your Leverage subscription is still running.")) {
            try await account.deleteAccount(password: "made-up")
        }
        #expect(accountStore.token.value == "made-up-account-session")
        #expect(localStore.token.value == lease)
        var revoked: [String] = []
        try await account.finishRevocation { revoked.append($0) }
        #expect(revoked.isEmpty)
    }

    @Test("the last admin's deletion is refused with its own error and keeps every credential")
    func lastAdmin() async throws {
        let (account, _) = try access(answer: .init(status: 403,
            json: #"{"error":"You are the only admin. Make another account an admin before deleting yours.","code":"last_admin"}"#))
        let lease = try #require(localStore.token.value)
        await #expect(throws: HostedSessionError.lastAdmin) {
            try await account.deleteAccount(password: "made-up")
        }
        #expect(accountStore.token.value == "made-up-account-session")
        #expect(localStore.token.value == lease)
    }

    @Test("an open checkout Stripe could not close refuses the deletion as retryable and keeps every credential")
    func billingUnavailable() async throws {
        let (account, _) = try access(answer: .init(status: 503,
            json: #"{"error":"Leverage couldn't close your open Stripe checkout.","code":"billing_unavailable"}"#))
        let lease = try #require(localStore.token.value)
        await #expect(throws: HostedSessionError.billingUnavailable) {
            try await account.deleteAccount(password: "made-up")
        }
        #expect(accountStore.token.value == "made-up-account-session")
        #expect(localStore.token.value == lease)
    }

    // FR-086: the running-subscription refusal says how to reach Stripe's
    // billing portal, so the Mac shows the service's own words, whole.
    @Test("a running-subscription refusal carries the service's own message, whole, for the sheet to show")
    func serviceMessage() async throws {
        let message = "Made-up refusal. If Stripe bills a subscription that Subscription doesn't show, cancel it in "
            + "Stripe's billing portal: on the web, sign in to your Leverage account, choose Delete account, "
            + "and open the portal from this message there."
        let body = String(decoding: try JSONEncoder().encode(["error": message, "code": "subscription_running"]),
            as: UTF8.self)
        let (account, _) = try access(answer: .init(status: 409, json: body))
        await #expect(throws: HostedSessionError.subscriptionRunning(message: message)) {
            try await account.deleteAccount(password: "made-up")
        }
    }

    @Test("a running-subscription refusal with no message, or a blank one, leaves the app's own line", arguments: [
        #"{"code":"subscription_running"}"#, #"{"error":"  ","code":"subscription_running"}"#,
    ])
    func noServiceMessage(json: String) async throws {
        let (account, _) = try access(answer: .init(status: 409, json: json))
        await #expect(throws: HostedSessionError.subscriptionRunning(message: nil)) {
            try await account.deleteAccount(password: "made-up")
        }
    }

    // The 503 texts may speak of the service's own billing setup, which the
    // Mac never shows: it keeps its own line for every 503.
    @Test("a billing_unavailable refusal carries no service text, whatever its body says")
    func billingUnavailableKeepsTheAppsLine() async throws {
        let (account, _) = try access(answer: .init(status: 503,
            json: #"{"error":"Made-up text about the service's billing setup.","code":"billing_unavailable"}"#))
        await #expect(throws: HostedSessionError.billingUnavailable) {
            try await account.deleteAccount(password: "made-up")
        }
    }

    @Test("a 503 without that code is an outage")
    func otherOutage() async throws {
        let (account, _) = try access(answer: .init(status: 503, json: #"{"error":"Down."}"#))
        await #expect(throws: HostedSessionError.unavailable) { try await account.deleteAccount(password: "made-up") }
    }

    @Test("a 409 without the subscription code is not read as a running subscription")
    func otherConflict() async throws {
        let (account, _) = try access(answer: .init(status: 409, json: #"{"error":"Something else."}"#))
        await #expect(throws: HostedSessionError.invalidResponse) {
            try await account.deleteAccount(password: "made-up")
        }
        #expect(accountStore.token.value == "made-up-account-session")
    }

    // Finding 4 of the fourth review of #301: the account deleted is the
    // open workspace's, not the one whose session was stored since.
    @Test("a hosted session stored since the workspace opened is not sent, and every credential is kept")
    func anotherSessionStored() async throws {
        let (account, host) = try access(answer: .init(status: 204, json: ""))
        let lease = try #require(localStore.token.value)
        try accountStore.save("made-up-session-of-another-account")
        await #expect(throws: HostedSessionError.onlineRequired) { try await account.deleteAccount(password: "made-up") }
        #expect(StubURLProtocol.requests(host: host).isEmpty)
        #expect(accountStore.token.value == "made-up-session-of-another-account")
        #expect(localStore.token.value == lease)
    }

    @Test("without a Keychain session nothing is sent")
    func signedOut() async throws {
        let (account, host) = try access(answer: .init(status: 204, json: ""))
        try accountStore.clear()
        await #expect(throws: HostedSessionError.rejected) { try await account.deleteAccount(password: "made-up") }
        #expect(StubURLProtocol.requests(host: host).isEmpty)
    }
}
