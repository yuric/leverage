import Testing

@testable import LeverageRunner

/// FR-209: an added agent's token, in a connect_agent answer or anywhere
/// else in a text, never reaches a recorded transcript.
struct TranscriptTokenFormTests {
    private let body = String(repeating: "aB3_-", count: 8) + "xyz"  // 43 characters

    @Test("every Leverage token form is replaced by the mark, wherever it is, without a set secret")
    func tokenForm() {
        #expect(body.count == 43)
        for prefix in ["lvs_", "lvh_", "lvo_"] {
            let text = "{\"seat_token\":\"\(prefix)\(body)\",\"text\":\"use \(prefix)\(body).\"}"
            let applied = TranscriptRedaction.none.apply(text)
            #expect(applied == "{\"seat_token\":\"[redacted]\",\"text\":\"use [redacted].\"}")
        }
    }

    @Test("text that only resembles a token is left alone")
    func notAToken() {
        let short = "lvs_" + String(body.prefix(42))
        #expect(TranscriptRedaction.none.apply(short + " and lvx_\(body)") == short + " and lvx_\(body)")
        #expect(TranscriptRedaction.none.apply("no token here") == "no token here")
    }

    @Test("the named seat token is still replaced, and a longer run after a token's 43 stays")
    func stillReplacesTheSeatToken() {
        let seat = "lvs_made-up-seat-token-for-transcripts"
        #expect(TranscriptRedaction(seatToken: seat).apply("a \(seat) b") == "a [redacted] b")
        #expect(TranscriptRedaction.none.apply("lvh_\(body)ZZ") == "[redacted]ZZ")
    }
}
