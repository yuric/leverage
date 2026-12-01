import Foundation
import Testing

@testable import LeverageKit
import LeverageTestSupport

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

    @Test("a provider's rules are its descriptor's http_outcomes, and a login has none",
          arguments: Provider.allCases)
    func rulesFromTheDescriptor(provider: Provider) {
        #expect(HTTPOutcomes.rules(for: provider) == (provider.descriptor.api?.httpOutcomes?.value ?? []))
        if provider.kind == .login {
            #expect(HTTPOutcomes.rules(for: provider).isEmpty)
            #expect(HTTPOutcomes.outcome(of: record(401), for: provider) == .failed)
        }
    }

    @Test("every generated rule may decide, and every one is invented until a reply is recorded",
          arguments: Provider.allCases.filter { $0.kind == .apiToken })
    func generatedRulesAreAdmitted(provider: Provider) {
        let rules = HTTPOutcomes.rules(for: provider)
        #expect(!rules.isEmpty, "\(provider)")
        for rule in rules {
            #expect(HTTPOutcomes.admits(rule), "\(provider) \(rule.status)")
            #expect(rule.basis == .invented)
            #expect(rule.replyFile.hasPrefix("opencode/\(provider.rawValue)/run-"))
        }
    }

    @Test("a token's 401 signs it out, a 429 is rate limited and a bare 403 fails, for every provider",
          arguments: Provider.allCases.filter { $0.kind == .apiToken })
    func tokenStatuses(provider: Provider) {
        #expect(HTTPOutcomes.outcome(of: record(401), for: provider) == .signedOut)
        #expect(HTTPOutcomes.outcome(of: record(429, code: "made_up"), for: provider) == .rateLimited)
        #expect(HTTPOutcomes.outcome(of: record(403), for: provider) == .failed)
        #expect(HTTPOutcomes.outcome(of: record(403, code: "permission_denied"), for: provider) == .failed)
        #expect(HTTPOutcomes.outcome(of: record(500), for: provider) == .failed)
    }

    @Test("a provider's spend reply is a spend limit with no reset time")
    func spendLimits() {
        let spend = RunOutcome.limit(window: .spend, resetAt: nil)
        #expect(HTTPOutcomes.outcome(of: record(402, code: "402"), for: .openrouter) == spend)
        #expect(HTTPOutcomes.outcome(of: record(402), for: .openrouter) == .failed)
        #expect(HTTPOutcomes.outcome(of: record(429, code: "credit_balance_exhausted"), for: .openaiApi) == spend)
        #expect(HTTPOutcomes.outcome(of: record(429, type: "insufficient_quota"), for: .openaiApi) == spend)
        #expect(HTTPOutcomes.outcome(of: record(429, code: "rate_limit_exceeded"), for: .openaiApi) == .rateLimited)
        #expect(HTTPOutcomes.outcome(of: record(402, type: "billing_error"), for: .claudeApi) == spend)
        #expect(HTTPOutcomes.outcome(of: record(402, code: "payment_required"), for: .geminiApi) == spend)
        #expect(HTTPOutcomes.outcome(of: record(402), for: .grokApi) == .failed)
    }

    // ADR 0009, FR-067: each rule follows the reply file it names. The file is
    // an opencode `error` line (opencode spike, section 3); its status and the
    // error fields of its body, bounded as a reply record keeps them, must come
    // to the outcome the file expects under the provider's rules. Each
    // provider's bare 403 file must fail.
    @Test("each rule's reply file, read as a reply record, comes to the outcome it expects",
          arguments: Provider.allCases.filter { $0.kind == .apiToken })
    func replyFilesShowTheirRules(provider: Provider) throws {
        let files = HTTPOutcomes.rules(for: provider).map(\.replyFile) + ["opencode/\(provider.rawValue)/run-forbidden.json"]
        for file in files {
            let (record, expect, window) = try Self.replyRecord(file, provider: provider)
            let outcome = HTTPOutcomes.outcome(of: record, for: provider)
            switch expect {
            case "limit": #expect(outcome == .limit(window: try #require(window), resetAt: nil), "\(file)")
            case "rate_limited": #expect(outcome == .rateLimited, "\(file)")
            case "signed_out": #expect(outcome == .signedOut, "\(file)")
            default: #expect(expect == "failed" && outcome == .failed, "\(file)")
            }
        }
    }

    /// The reply record of an opencode reply file's `error` line, with the
    /// outcome and window its meta expects.
    private static func replyRecord(_ file: String, provider: Provider) throws
        -> (HTTPReplyRecord, String, LimitWindow?)
    {
        let data = try Data(contentsOf: StandIns.replies.appendingPathComponent(file))
        let reply = try JSONDecoder().decode(JSONValue.self, from: data)
        let meta = try #require(reply["meta"])
        #expect(meta["provider"]?.stringValue == provider.rawValue, "\(file)")
        let stdout = try #require(reply["stdout"]?.stringValue)
        let line = try #require(stdout.split(separator: "\n").first)
        let error = try #require(try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))["error"])
        let status = try #require(error["status"]?.intValue)
        let body = try #require(error["response"]?["body"]?.stringValue)
        let response = ProviderHTTP.Response(status: status, headers: [:], body: Data(body.utf8))
        let window = meta["expect_window"]?.stringValue.flatMap(LimitWindow.init(rawValue:))
        return (HTTPReplyRecord(response, provider: provider), try #require(meta["expect"]?.stringValue), window)
    }
}
