import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit

@Suite("Hosted Leverage sessions", .serialized)
struct HostedSessionTests {
    static let host = "accounts.ageoflever.com"
    static let id = "9aae1447-661d-4d90-8b65-35db141124ab"
    static let user = #"{"id":"\#(id)","email_address":"owner@example.invalid","email_verified":true}"#

    @Test("the native account contract authenticates, validates and revokes a bearer without cookies")
    func nativeContract() async throws {
        let session = StubURLProtocol.session(host: Self.host, answers: [
            .init(status: 201, json: #"{"token":"synthetic-session","user":\#(Self.user)}"#),
            .init(status: 200, json: #"{"user":\#(Self.user)}"#),
            .init(status: 204, json: ""),
        ])
        let client = HostedSessionClient(session: session)
        let login = try await client.signIn(.init(emailAddress: "owner@example.invalid", password: "made-up"))
        #expect(login.user.id == UUID(uuidString: Self.id))
        #expect(try await client.validate(login.token).id == login.user.id)
        try await client.revoke(login.token)
        let sent = StubURLProtocol.requests(host: Self.host)
        #expect(sent.map(\.method) == ["POST", "GET", "DELETE"])
        #expect(sent.allSatisfy { $0.url?.absoluteString == "https://accounts.ageoflever.com/session" })
        #expect(sent.map { $0.header("Authorization") } == [nil, "Bearer synthetic-session", "Bearer synthetic-session"])
        let body = try JSONDecoder().decode([String: [String: String]].self, from: #require(sent.first?.body))
        #expect(body == ["session": ["email_address": "owner@example.invalid", "password": "made-up"]])
    }

    @Test("unverified identities and untrusted workspace addresses are rejected")
    func rejectsInvalidResponsesAndDestinations() async throws {
        let session = StubURLProtocol.session(host: Self.host, answer: .init(
            status: 200, json: #"{"user":{"id":"\#(Self.id)","email_address":"owner@example.invalid","email_verified":false}}"#))
        let client = HostedSessionClient(session: session)
        await #expect(throws: HostedSessionError.invalidResponse) { _ = try await client.validate("synthetic-session") }
        for address in ["https://example.invalid", "http://127.0.0.1@example.invalid", "http://127.0.0.1:80"] {
            await #expect(throws: HostedSessionError.invalidResponse) {
                _ = try await client.exchange("synthetic-session", at: URL(string: address)!)
            }
        }
    }

    @Test("only the grant endpoint's own JSON refusal is a hosted rejection", arguments: [true, false])
    func grantRefusal(authoritative: Bool) async throws {
        let host = "grant-\(authoritative).test"
        let message = authoritative ? "A valid Leverage credential is required." : "Sign in to Leverage again."
        let session = StubURLProtocol.session(host: host, answer: .init(status: 401, json: #"{"error":"\#(message)"}"#))
        let client = HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!)
        await #expect(throws: authoritative ? HostedSessionError.rejected : HostedSessionError.invalidResponse) {
            _ = try await client.exchange("synthetic-session", at: URL(string: "http://127.0.0.1:47130")!)
        }
    }
}
