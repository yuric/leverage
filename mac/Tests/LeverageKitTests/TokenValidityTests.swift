import Foundation
import Testing

@testable import LeverageKit

/// A token's verdict from its validity reply (ADR 0022 step 10), moved from
/// the helper's token check: the same table as the helper's
/// `TokenChecksTests` "token_works classifies provider responses", and the
/// xAI block flags, moved from `TokenReaderFixtureTests`.
@Suite("Token validity")
struct TokenValidityTests {
    @Test("an xAI key's reply is judged by its status and its block flags", arguments: [
        (200, "{}", TokenVerdict.works),
        (200, "{\"api_key_blocked\":true}", .rejected),
        (200, "{\"api_key_disabled\":true}", .rejected),
        (200, "{\"team_blocked\":true}", .rejected),
        (401, "{}", .rejected), (403, "{}", .rejected), (503, "{}", .noAnswer),
        (200, "invalid", .noAnswer), (302, "{}", .noAnswer),
    ])
    func xaiKey(status: Int, body: String, verdict: TokenVerdict) {
        #expect(TokenValidity.verdict(status: status, body: Data(body.utf8), reader: .xaiKey) == verdict)
    }

    @Test("every other reader takes a 200 as working, whatever its body",
          arguments: TokenReaderKind.allCases.filter { $0 != .xaiKey })
    func otherReaders(reader: TokenReaderKind) {
        for body in ["{}", "invalid", "{\"api_key_blocked\":true}"] {
            #expect(TokenValidity.verdict(status: 200, body: Data(body.utf8), reader: reader) == .works)
        }
        #expect(TokenValidity.verdict(status: 401, body: Data(), reader: reader) == .rejected)
        #expect(TokenValidity.verdict(status: 403, body: Data(), reader: reader) == .rejected)
        #expect(TokenValidity.verdict(status: 500, body: Data(), reader: reader) == .noAnswer)
        #expect(TokenValidity.verdict(status: 200, body: Data(), reader: nil) == .works)
    }

    @Test("a reply from ProviderHTTP is judged by its provider's reader")
    func fromResponse() {
        let blocked = ProviderHTTP.Response(status: 200, headers: [:], body: Data("{\"team_blocked\":true}".utf8))
        #expect(TokenValidity.verdict(of: blocked, provider: .grokApi) == .rejected)
        #expect(TokenValidity.verdict(of: blocked, provider: .openrouter) == .works)
    }

    @Test("Grok's three documented block flags each make its token check fail",
          arguments: ["api_key_blocked", "api_key_disabled", "team_blocked"])
    func xaiKeyBlocked(flag: String) {
        #expect(TokenValidity.xaiKeyBlocked(in: Data(#"{"\#(flag)":true}"#.utf8)) == true)
        #expect(TokenValidity.xaiKeyBlocked(in: Data(#"{"\#(flag)":false}"#.utf8)) == false)
        #expect(TokenValidity.xaiKeyBlocked(in: Data(#"{"\#(flag)":"false"}"#.utf8)) == nil)
    }
}
