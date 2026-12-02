import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit

/// The deploy receipt goes from the hosting service's answer to
/// record_deploy_receipt byte for byte (FR-178).
@Suite("Deploy receipt, byte for byte (FR-178)")
struct RawReceiptTests {
    /// A receipt as a hosting service might write it: members out of
    /// order, spaces, an escaped slash and a Unicode escape.
    static let receiptText = #"{ "signature" : "MEUCIQ\/made+up==", "address":"https:\/\/pocket-to-do-7k2q.apps.example", "key_id":"hosting-p256-1","grant_id":"grant_abc","image_digest":"5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e","action_id":"00000000-0000-4000-8000-000000000301","task_id":"00000000-0000-4000-8000-000000000302","workspace_id":"00000000-0000-4000-8000-000000000303","signed_at":"2026-12-01T10:05:40.125Z" }"#

    static var deployText: String {
        #"{"deploy_id":"deploy_x","grant_id":"grant_abc","image_digest":"5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e","#
            + #""state":"succeeded","step":"receipt","failure":null,"app":{"name":"x"},"receipt": "#
            + receiptText + #", "finished_at":"2026-12-01T10:05:41.000Z"}"#
    }

    @Test("a member's value is read out as its exact bytes")
    func memberBytes() throws {
        let data = Data(Self.deployText.utf8)
        #expect(RawJSON.member("receipt", in: data) == Data(Self.receiptText.utf8))
        #expect(RawJSON.member("failure", in: data) == Data("null".utf8))
        #expect(RawJSON.member("app", in: data) == Data(#"{"name":"x"}"#.utf8))
        #expect(RawJSON.member("missing", in: data) == nil)
        #expect(RawJSON.member("a", in: Data(#"{"a":1,"a":2}"#.utf8)) == nil, "a repeated member")
        #expect(RawJSON.member("a", in: Data(#"{"a":1} x"#.utf8)) == nil, "trailing text")
        #expect(RawJSON.member("a", in: Data(#"{"a":"unterminated}"#.utf8)) == nil)
        #expect(RawJSON.member("a", in: Data(#"[{"a":1}]"#.utf8)) == nil, "not an object")
        #expect(RawJSON.member("b", in: Data(#"{"a":"}\"{","b":[1,{"c":"]"}]}"#.utf8))
            == Data(#"[1,{"c":"]"}]"#.utf8))
    }

    @Test("the hosting client keeps the receipt's text, and the helper's call sends exactly it")
    func clientToServer() async throws {
        let hostingHost = "hosting-raw-\(UUID().uuidString.lowercased()).test"
        let hostingSession = StubURLProtocol.session(
            host: hostingHost, answer: .init(status: 200, body: Data(Self.deployText.utf8)))
        let accountsHost = "accounts-raw-\(UUID().uuidString.lowercased()).test"
        let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(900))
        _ = StubURLProtocol.session(host: accountsHost, answer: .init(
            status: 201, json: #"{"token": "lht2.madeUp", "audience": "leverage-hosting", "expires_at": "\#(expires)"}"#))
        let hosting = HostingClient(
            baseURL: URL(string: "https://\(hostingHost)")!, session: { "lvh_madeUp" }, urlSession: hostingSession,
            accountsURL: URL(string: "https://\(accountsHost)")!)
        let deploy = try await hosting.readDeploy("deploy_x")
        let text = try #require(deploy.receiptJSON)
        #expect(text == Data(Self.receiptText.utf8))

        let body = try RecordDeployReceiptRequest(receiptJSON: text)
        #expect(body.receipt.signedAt == "2026-12-01T10:05:40.125Z")
        #expect(body.receipt.address == "https://pocket-to-do-7k2q.apps.example")

        let apiHost = "api-raw-\(UUID().uuidString.lowercased()).test"
        let outcome = #"{"key":"k","command":"record_deploy_receipt","outcome":"completed","result":null,"refusal":null}"#
        let apiSession = StubURLProtocol.session(host: apiHost, answer: .init(status: 200, json: outcome))
        _ = try await HelperClient(baseURL: URL(string: "http://\(apiHost)")!, helperToken: "lvh_x", session: apiSession)
            .recordDeployReceipt(actionID: UUID(), body, key: IdempotencyKey())
        let sent = try #require(StubURLProtocol.requests(host: apiHost).first?.body)
        #expect(sent == Data(#"{"receipt":"#.utf8) + Data(Self.receiptText.utf8) + Data("}".utf8))
    }

    @Test("receipt text that is not a receipt is refused")
    func notAReceipt() {
        #expect(throws: (any Error).self) { try RecordDeployReceiptRequest(receiptJSON: Data(#"{"key_id":"x"}"#.utf8)) }
    }
}
