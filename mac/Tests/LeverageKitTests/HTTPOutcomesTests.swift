import Foundation
import Testing

@testable import LeverageKit

/// The `http_outcomes` evaluator (ADR 0022 §1.4, FR-067): a provider's rules
/// over the bounded reply record turn a failed request into a `RunOutcome`.
/// A reply no rule names is `failed`; a 403 signs out only under a rule
/// that names an error code; a limit needs a rule that names an error field
/// or a header; every rule names the reply file that shows it.
@Suite("HTTP outcomes")
struct HTTPOutcomesTests {
    private func record(
        _ status: Int, code: String? = nil, type: String? = nil, headers: [String: String] = [:]
    ) -> HTTPReplyRecord {
        HTTPReplyRecord(
            status: status, headers: headers, allowedHeaders: Array(headers.keys), errorCode: code, errorType: type)
    }

    private func rule(
        _ status: Int, codes: [String] = [], header: String? = nil, _ outcome: HTTPOutcomeRule.Outcome,
        reply: String = "http-made-up.json"
    ) -> HTTPOutcomeRule {
        HTTPOutcomeRule(
            status: status, errorCodes: codes, header: header, outcome: outcome, replyFile: reply, basis: .invented)
    }

    /// The proposal's example rules for OpenRouter (§1.2), as made-up data.
    private var example: [HTTPOutcomeRule] {
        [
            rule(402, codes: ["insufficient_credits"], .limit(.spend), reply: "http-limit-spend.json"),
            rule(429, .rateLimited, reply: "http-rate-limited.json"),
            rule(401, .signedOut, reply: "http-signed-out.json"),
            rule(403, codes: ["invalid_api_key"], .signedOut, reply: "http-signed-out-403.json"),
        ]
    }

    @Test("each rule's reply gives its outcome")
    func rulesGiveOutcomes() {
        #expect(HTTPOutcomes.outcome(of: record(402, code: "insufficient_credits"), rules: example)
            == .limit(window: .spend, resetAt: nil))
        #expect(HTTPOutcomes.outcome(of: record(429), rules: example) == .rateLimited)
        #expect(HTTPOutcomes.outcome(of: record(401), rules: example) == .signedOut)
        #expect(HTTPOutcomes.outcome(of: record(403, code: "invalid_api_key"), rules: example) == .signedOut)
        #expect(HTTPOutcomes.outcome(of: record(403, type: "invalid_api_key"), rules: example) == .signedOut)
    }

    @Test("a reply no rule names is a failure", arguments: [400, 402, 403, 404, 500, 503])
    func unnamedReplyFails(status: Int) {
        #expect(HTTPOutcomes.outcome(of: record(status, code: "model_not_found"), rules: example) == .failed)
        #expect(HTTPOutcomes.outcome(of: record(status), rules: []) == .failed)
    }

    @Test("a bare 403 is a failure, even under a rule that names no code")
    func bare403() {
        let loose = [rule(403, .signedOut), rule(403, .rateLimited), rule(403, header: "retry-after", .limit(.spend))]
        #expect(HTTPOutcomes.outcome(of: record(403), rules: loose) == .failed)
        #expect(HTTPOutcomes.outcome(of: record(403, code: "region_not_allowed"), rules: loose) == .failed)
        #expect(HTTPOutcomes.outcome(of: record(403, headers: ["retry-after": "1"]), rules: loose) == .failed)
        for loose in loose { #expect(!HTTPOutcomes.admits(loose)) }
    }

    @Test("a limit rule that names no error field and no header never decides")
    func limitNeedsAField() {
        let unnamed = rule(429, .limit(.fiveHour))
        #expect(!HTTPOutcomes.admits(unnamed))
        #expect(HTTPOutcomes.outcome(of: record(429), rules: [unnamed]) == .failed)
        let byHeader = rule(429, header: "x-made-up-window-reset", .limit(.fiveHour))
        #expect(HTTPOutcomes.admits(byHeader))
        #expect(HTTPOutcomes.outcome(of: record(429), rules: [byHeader]) == .failed)
        #expect(HTTPOutcomes.outcome(of: record(429, headers: ["x-made-up-window-reset": "1"]), rules: [byHeader])
            == .limit(window: .fiveHour, resetAt: nil))
    }

    @Test("a rule that names no reply file never decides")
    func ruleNeedsReply() {
        let noReply = rule(401, .signedOut, reply: "")
        #expect(!HTTPOutcomes.admits(noReply))
        #expect(HTTPOutcomes.outcome(of: record(401), rules: [noReply]) == .failed)
    }

    @Test("the first admitted rule that matches decides")
    func firstMatch() {
        let rules = [rule(429, codes: ["weekly_limit"], .limit(.weekly)), rule(429, .rateLimited)]
        #expect(HTTPOutcomes.outcome(of: record(429, code: "weekly_limit"), rules: rules)
            == .limit(window: .weekly, resetAt: nil))
        #expect(HTTPOutcomes.outcome(of: record(429, code: "other"), rules: rules) == .rateLimited)
    }

    @Test("no provider has rules yet, so every reply is a failure until phase 2 adds them",
          arguments: Provider.allCases)
    func noRulesYet(provider: Provider) {
        #expect(HTTPOutcomes.rules(for: provider).isEmpty)
        #expect(HTTPOutcomes.outcome(of: record(401), for: provider) == .failed)
    }
}
