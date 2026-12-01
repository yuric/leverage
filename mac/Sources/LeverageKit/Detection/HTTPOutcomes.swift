import Foundation

/// One rule of a provider's `http_outcomes` (ADR 0022 §1.2, §1.4): a reply
/// status, and the error codes or header that must be present, that give an
/// outcome. Like a `DetectorRule`, it names the reply file that shows it.
public struct HTTPOutcomeRule: Equatable, Sendable {
    /// What a matching reply comes to.
    public enum Outcome: Equatable, Sendable {
        case limit(LimitWindow)
        case rateLimited
        case signedOut
    }

    public let status: Int
    /// Values of `error.code` or `error.type`, any one of which matches;
    /// empty matches any.
    public let errorCodes: [String]
    /// A response header the reply must have, by lowercase name; nil for none.
    public let header: String?
    public let outcome: Outcome
    /// The reply file that shows the rule.
    public let replyFile: String
    public let basis: ReplyBasis

    public init(
        status: Int, errorCodes: [String] = [], header: String? = nil, outcome: Outcome, replyFile: String,
        basis: ReplyBasis
    ) {
        self.status = status
        self.errorCodes = errorCodes
        self.header = header?.lowercased()
        self.outcome = outcome
        self.replyFile = replyFile
        self.basis = basis
    }
}

/// The `http_outcomes` evaluator (ADR 0022 §1.4, PRD FR-067): a failed
/// request's `HTTPReplyRecord` to a `RunOutcome`, from the rules of the
/// credential's provider. Any reply no admitted rule names is `failed`. A
/// limit's reset time is never estimated: it is nil.
public enum HTTPOutcomes {
    /// The rules of `provider`'s descriptor.
    ///
    /// TODO(ADR 0022 phase 2, migration step 12a or 12b): the rules become
    /// the provider descriptor's `api.http_outcomes`, with their schema in
    /// `api/contract/meta/providers.schema.json`, generated into
    /// `ProviderAPI`, and each wire family's reply files under
    /// `mac/Tests/StandIns/replies/`. Until a run sends a provider request
    /// no provider has one, so every reply is `failed`.
    public static func rules(for provider: Provider) -> [HTTPOutcomeRule] { [] }

    /// The outcome of `reply` under `provider`'s rules.
    public static func outcome(of reply: HTTPReplyRecord, for provider: Provider) -> RunOutcome {
        outcome(of: reply, rules: rules(for: provider))
    }

    /// The outcome of `reply` under the first admitted rule it matches, or
    /// `failed`.
    public static func outcome(of reply: HTTPReplyRecord, rules: [HTTPOutcomeRule]) -> RunOutcome {
        guard let rule = rules.first(where: { admits($0) && matches(reply, $0) }) else { return .failed }
        switch rule.outcome {
        case .limit(let window): return .limit(window: window, resetAt: nil)
        case .rateLimited: return .rateLimited
        case .signedOut: return .signedOut
        }
    }

    /// Whether `rule` may decide an outcome (FR-067): it names its reply
    /// file; a 403 counts only under a named error code, so a refusal for one
    /// model or region never signs the credential out; and a limit names an
    /// error code or a header.
    public static func admits(_ rule: HTTPOutcomeRule) -> Bool {
        guard !rule.replyFile.isEmpty else { return false }
        if rule.status == 403, rule.errorCodes.isEmpty { return false }
        if case .limit = rule.outcome, rule.errorCodes.isEmpty, rule.header == nil { return false }
        return true
    }

    private static func matches(_ reply: HTTPReplyRecord, _ rule: HTTPOutcomeRule) -> Bool {
        guard reply.status == rule.status else { return false }
        if !rule.errorCodes.isEmpty {
            let fields = [reply.errorCode, reply.errorType].compactMap { $0 }
            guard fields.contains(where: rule.errorCodes.contains) else { return false }
        }
        if let header = rule.header, reply.headers[header] == nil { return false }
        return true
    }
}
