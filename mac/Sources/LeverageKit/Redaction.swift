import Foundation

/// What is removed from a line before the Mac side writes it (plan CL-29):
/// Leverage's tokens, recognised by their prefix (`lvs_` seat, `lvh_`
/// helper, `lvo_` owner session, IN-18; `lwg_` workspace grant; `lht2.`
/// hosting token), key-shaped provider tokens (TK-5),
/// the value of a bearer header, email addresses, and any value the caller
/// names. A tool's raw output is never logged at all.
public enum Redaction {
    /// One rule: a pattern, what replaces a match of it in a log line, and,
    /// for a match that keeps text of its own (the word before a bearer
    /// value), the template that text is kept by when the whole value is
    /// replaced by a caller's mark.
    private struct Rule {
        let pattern: String
        let template: String
        /// Kept ahead of the caller's mark by `redactingTokens`; nil when the
        /// whole match is replaced.
        let keptBeforeMark: String?

        init(_ pattern: String, _ template: String, keptBeforeMark: String? = nil) {
            self.pattern = pattern
            self.template = template
            self.keptBeforeMark = keptBeforeMark
        }
    }

    /// The rules for credentials, which `redactingTokens` also applies. The
    /// patterns are compiled where they are used: NSRegularExpression is not
    /// Sendable everywhere this builds (Linux), and logging is not on a hot
    /// path.
    private static let tokenRules: [Rule] = [
        Rule(#"\b((?:lv[sho]|lwg)_)[A-Za-z0-9_\-]{8,}"#, "$1[removed]"),
        Rule(#"\blht2\.[A-Za-z0-9_-]{1,400}\.[A-Za-z0-9_-]{1,100}"#, "lht2.[removed]"),
        // A JWT (a Codex or ChatGPT access token) and a Google access token.
        Rule(#"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#, "[removed]"),
        Rule(#"\bya29\.[A-Za-z0-9_-]{20,}"#, "[removed]"),
        // The value of an Authorization header, whatever its shape.
        Rule(#"(?i)\b(authorization\s*[:=]\s*["']?bearer)\s+[^\s"',;]+"#, "$1 [removed]",
            keptBeforeMark: "$1 "),
        // Otherwise only a value that looks like a credential: the word
        // "bearer" in prose is left.
        Rule(#"(?i)\b(bearer)\s+[A-Za-z0-9._~+/=-]{16,}"#, "$1 [removed]", keptBeforeMark: "$1 "),
        Rule(#"\b(?:sk-|xai-|AIza)[A-Za-z0-9_-]{16,}"#, "[removed]"),
    ]
    private static let rules = tokenRules + [
        Rule(#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)+"#, "[email removed]"),
    ]

    /// `text` with each credential the token rules know (Leverage tokens,
    /// JWTs, Google access tokens, provider keys, bearer values; not email
    /// addresses) replaced by `mark`: the value whole, or for a bearer
    /// value the word before it kept. For text whose other content must
    /// stay as it is, such as a run's transcript.
    public static func redactingTokens(in text: String, with mark: String) -> String {
        let mark = NSRegularExpression.escapedTemplate(for: mark)
        var result = text
        for rule in tokenRules {
            let expression = try! NSRegularExpression(pattern: rule.pattern)
            let range = NSRange(result.startIndex..., in: result)
            result = expression.stringByReplacingMatches(
                in: result, range: range, withTemplate: (rule.keptBeforeMark ?? "") + mark)
        }
        return result
    }

    /// `text` with every token, bearer value, email address and named value
    /// removed.
    public static func redact(_ text: String, removing secrets: [String] = []) -> String {
        var result = text
        for secret in secrets where !secret.isEmpty {
            result = result.replacingOccurrences(of: secret, with: "[removed]")
        }
        for rule in rules {
            // The patterns are constants; a mistake in one fails every test.
            let expression = try! NSRegularExpression(pattern: rule.pattern)
            let range = NSRange(result.startIndex..., in: result)
            result = expression.stringByReplacingMatches(
                in: result, range: range, withTemplate: rule.template)
        }
        return result
    }
}
