import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@Suite("OwnerClient spend ceiling")
struct OwnerClientSpendCeilingTests {
    private static let credential = UUID(uuidString: "00000000-0000-4000-8000-0000000000A5")!

    private func client(_ host: String, _ answer: StubURLProtocol.Answer) throws -> OwnerClient {
        OwnerClient(
            baseURL: try #require(URL(string: "http://\(host):3000")), sessionToken: "lvo_made-up-ceiling-token",
            session: StubURLProtocol.session(host: host, answer: answer))
    }

    @Test("setting the ceiling posts the decimal string to the credential with the key")
    func sendsTheCeiling() async throws {
        let host = "ceiling-ok.test"
        let client = try client(host, .init(
            status: 200, json: #"{"key":"k","command":"set_spend_ceiling","outcome":"completed","result":null,"refusal":null}"#))
        let key = try #require(IdempotencyKey("key-set-ceiling"))

        _ = try await client.setSpendCeiling(credentialID: Self.credential, ceiling: "5.00", key: key)

        let request = try #require(StubURLProtocol.requests(host: host).first)
        #expect(request.method == "POST")
        #expect(request.url?.path == "/v1/owner/credentials/00000000-0000-4000-8000-0000000000a5/ceiling")
        #expect(request.header("Idempotency-Key") == "key-set-ceiling")
        #expect(request.header("Authorization") == "Bearer lvo_made-up-ceiling-token")
        let body = try #require(request.body)
        #expect(try JSONDecoder().decode(JSONValue.self, from: body) == .object(["run_spend_ceiling": .string("5.00")]))
    }

    @Test("an unknown credential and a bad value are thrown with their status",
          arguments: [(404, "not_found"), (422, "invalid")])
    func errors(status: Int, code: String) async throws {
        let client = try client("ceiling-\(status).test", .init(status: status, json: """
            {"error":{"code":"\(code)","message":"made-up message"}}
            """))
        do {
            _ = try await client.setSpendCeiling(credentialID: Self.credential, ceiling: "0", key: IdempotencyKey())
            Issue.record("no error thrown")
        } catch let error as TransportError {
            #expect(error.code.rawValue == code)
            #expect(error.status == status)
        }
    }

    @Test("a credential decodes with a spend ceiling and without one")
    func decodesTheCeiling() throws {
        func credential(_ extra: String) throws -> Credential {
            try LeverageJSON.decoder().decode(Credential.self, from: Data("""
                {"id":"00000000-0000-4000-8000-0000000000a5","kind":"api_token","provider":"openai_api","name":"Work",
                 "state":"active","position":0\(extra)}
                """.utf8))
        }
        #expect(try credential(#","run_spend_ceiling":"5.00""#).runSpendCeiling == "5.00")
        #expect(try credential(#","run_spend_ceiling":null"#).runSpendCeiling == nil)
        #expect(try credential("").runSpendCeiling == nil)
    }
}
