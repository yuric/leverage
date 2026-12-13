import Testing

@testable import LeverageRunner

/// FR-209: an added agent's token, in a connect_agent answer or anywhere
/// else in a text, never reaches a recorded transcript, in every form the
/// server refuses in stored text (`lv[sho]_` and `lwg_`).
struct TranscriptTokenFormTests {
    private let body = String(repeating: "aB3_-", count: 8) + "xyz"  // 43 characters

    @Test("every token form the server refuses is removed from a transcript, without a set secret")
    func tokenForm() {
        #expect(body.count == 43)
        for prefix in ["lvs_", "lvh_", "lvo_", "lwg_"] {
            let text = "{\"seat_token\":\"\(prefix)\(body)\",\"text\":\"use \(prefix)\(body).\"}"
            let applied = TranscriptRedaction.none.apply(text)
            #expect(!applied.contains(body), "\(prefix)")
            #expect(applied.contains(TranscriptRedaction.mark), "\(prefix)")
        }
    }

    @Test("a condition check can mention a signed receipt without recording its credentials")
    func receipt() {
        for key in ["X-Goog-Credential", "X-Goog-Signature", "X-Amz-Security-Token"] {
            let link = "https://example.invalid/?\(key)=sample-value&view=full"
            let cleaned = TranscriptRedaction.none.apply(link)
            #expect(!cleaned.contains("sample-value"))
            #expect(cleaned.contains("view=full"))
        }
    }

    @Test("the named seat token is still replaced")
    func stillReplacesTheSeatToken() {
        let seat = "lvs_made-up-seat-token-for-transcripts"
        #expect(!TranscriptRedaction(seatToken: seat).apply("a \(seat) b").contains(seat))
        #expect(TranscriptRedaction.none.apply("no token here") == "no token here")
    }
}
