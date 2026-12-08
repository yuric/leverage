import Foundation

/// What is removed from a line before the Mac side writes it (plan CL-29),
/// and, by `redactingTokens`, from a run's transcript: Leverage's tokens,
/// recognised by their prefix (`lvs_` seat, `lvh_` helper, `lvo_` owner
/// session, IN-18; `lwg_` workspace grant; `lht2.` hosting token); JWTs and
/// Google access tokens; key-shaped provider tokens (TK-5) and GitHub, npm
/// and AWS key id tokens; the value of an Authorization bearer header and a
/// bearer value that looks like a credential; the password of a URL; the
/// value of a secret-named key (a password, a refresh token, an API key) in
/// JSON or dictionary text; private key blocks, whole or cut short; email
/// addresses (logs only); and any value the caller names. The rules also
/// find a value in JSON-escaped text and after a terminal colour code.
/// Every quantifier of a token rule is bounded, so a long run of token
/// characters neither hides a later token nor makes a rule slow. A tool's
/// raw output is never logged at all.
public enum Redaction {
    /// One rule: a pattern, what replaces a match of it in a log line, and,
    /// for a match that keeps text of its own (the word before a bearer
    /// value), the template that text is kept by when the whole value is
    /// replaced by a caller's mark.
    private struct Rule: Sendable {
        let pattern: String
        let template: String
        /// Kept ahead of the caller's mark by `redactingTokens`; nil when the
        /// whole match is replaced.
        let keptBeforeMark: String?
        /// When set, a match is replaced only if it passes.
        let accepts: (@Sendable (Substring) -> Bool)?

        init(
            _ pattern: String, _ template: String, keptBeforeMark: String? = nil,
            accepts: (@Sendable (Substring) -> Bool)? = nil
        ) {
            self.pattern = pattern
            self.template = template
            self.keptBeforeMark = keptBeforeMark
            self.accepts = accepts
        }
    }

    /// `prefix`, a pattern of bounded length, where a token with a short
    /// or common prefix may start: not after a letter or digit, except
    /// right after an escaped `\n`, `\r` or `\t` in JSON text, or after a
    /// terminal colour code, raw or JSON-escaped. The prefix comes first,
    /// so the look back is made only where it is found.
    private static func atStart(_ prefix: String) -> String {
        let prefix = "(?:\(prefix))"
        return prefix + "(?:(?<![A-Za-z0-9]\(prefix))" + #"|(?<=\\[nrt]"# + prefix + ")"
            + #"|(?<=\x{1B}\[[0-9;]{0,16}m"# + prefix + ")" + #"|(?<=\\u001[bB]\[[0-9;]{0,16}m"# + prefix + "))"
    }

    /// The names of keys whose value is a secret, in any case and with or
    /// without `_` or `-` between their words.
    private static let secretKeys =
        #"(?:refresh[_-]?token|access[_-]?token|id[_-]?token|device[_-]?token|client[_-]?secret|private[_-]?key|api[_-]?key|password)"#

    /// The header of a private key block: PEM, OpenSSH or PGP.
    private static let keyHeader = #"-----BEGIN (?:[A-Z0-9]{1,20} ){0,4}PRIVATE KEY(?: BLOCK)?-----"#

    /// A value found by what comes before it (a secret-named key, an
    /// Authorization header, the word bearer) is taken whole up to 65,536
    /// characters, so a long value, such as a JWT over 4 KB, leaves no tail
    /// and redacting again changes nothing. The bound stays: an unbounded
    /// match of a few hundred thousand characters makes NSRegularExpression
    /// give the rule up, and every later value it would remove is kept.
    ///
    /// The rules for credentials, which `redactingTokens` also applies, in
    /// order: a private key first, so no other rule cuts into its body. The
    /// patterns are compiled where they are used: NSRegularExpression is not
    /// Sendable everywhere this builds (Linux), and logging is not on a hot
    /// path.
    private static let tokenRules: [Rule] = [
        // A private key block, whole; its body never runs into the next
        // `-----`, so a header with no END line is cheap to give up on.
        Rule(keyHeader + #"(?:[A-Za-z0-9+/=\s:,.\\]|-(?!----)){0,65536}+-----END (?:[A-Z0-9]{1,20} ){0,4}PRIVATE KEY(?: BLOCK)?-----"#,
             "[removed]"),
        // A private key block whose END line is missing, as when output was
        // cut: its header and the lines of its body that follow, also when
        // each line starts with indentation, a quote's `>`, a diff's `+` or
        // a `|`.
        Rule(keyHeader + #"(?:(?:[ \t]*(?:\r?\n|\\r\\n|\\n))++[ \t>+|]{0,16}+(?:[A-Za-z][A-Za-z-]{0,30}:[ \t][^\r\n\\]{0,256}+|(?:[A-Za-z0-9+/=]|\\/){1,4096}+)){1,4096}+"#,
             "[removed]"),
        Rule(#"((?:lv[sho]|lwg)_)[A-Za-z0-9_\-]{8,4096}"#, "$1[removed]"),
        Rule(#"lht2\.[A-Za-z0-9_-]{1,512}\.[A-Za-z0-9_-]{1,512}"#, "lht2.[removed]"),
        // A JWT (a Codex or ChatGPT access token), also after word
        // characters: a match starts only where a run of token characters
        // starts, keeping up to 64 of them before `eyJ`, so a long run is
        // tried once.
        Rule(#"(?<![A-Za-z0-9_-])([A-Za-z0-9_-]{0,64}?)eyJ[A-Za-z0-9_-]{10,4096}+\.[A-Za-z0-9_-]{10,4096}+\.[A-Za-z0-9_-]{10,4096}+"#,
             "$1[removed]", keptBeforeMark: "$1"),
        // A Google access token, dots and all.
        Rule(#"ya29\.[A-Za-z0-9._-]{20,4096}+"#, "[removed]"),
        // GitHub, npm and AWS access key id tokens.
        Rule(#"gh[pousr]_[A-Za-z0-9]{36,255}"#, "[removed]"),
        Rule(#"github_pat_[A-Za-z0-9_]{22,255}"#, "[removed]"),
        Rule(atStart("npm_") + #"[A-Za-z0-9]{36}(?![A-Za-z0-9])"#, "[removed]"),
        Rule(atStart("AKIA|ASIA") + #"[0-9A-Z]{16}(?![A-Za-z0-9])"#, "[removed]"),
        // The password of a URL, up to the last `@` before its host, also
        // with JSON-escaped slashes; its scheme, user and host stay. A `?`,
        // `#` or `,` ends it: `host:3000?email=a@b` holds no password.
        Rule(#"(:(?:\\?/){2}[^/\s:@\\"'`]{0,256}+:)[^\s/\\"'`?#,]{1,256}(?=@)"#, "$1[removed]", keptBeforeMark: "$1"),
        // The value of a secret-named key in JSON or dictionary text, double
        // or single quoted (a credentials file, a tool call's input); the
        // key stays.
        Rule(#"(?i)((["'])"# + secretKeys + #"\2\s{0,16}:\s{0,16}(["']))(?:\\.|(?!\3)[^\\\r\n]){1,65536}+"#,
             "$1[removed]", keptBeforeMark: "$1"),
        // The same in JSON-escaped text, where its quotes are `\"`, a
        // quote or backslash of the value's own is `\\\"` or `\\\\`, and
        // another escape (`\/`, `\n`) stands for one character.
        Rule(#"(?i)(\\""# + secretKeys + #"\\"\s{0,16}:\s{0,16}\\")(?:\\\\(?:\\["\\]|[^\\])|\\[^"\\]|[^\\"\r\n]){1,65536}+"#,
             "$1[removed]", keptBeforeMark: "$1"),
        // The value of an Authorization header, whatever its shape and
        // however its key is quoted; not a placeholder in code, such as
        // `\(token)`, `${token}`, `<token>` or `%s`.
        Rule(#"(?i)(authorization(?:\\?["'])?[ \t]{0,16}[:=][ \t]{0,16}(?:\\?["'`])?[ \t]{0,16}bearer[ \t]{1,16})(?![\\$%<{\[(])(?:\\/|[^\s"'`,;\\]){1,65536}+"#,
             "$1[removed]", keptBeforeMark: "$1"),
        // Otherwise only a bearer value that looks like a credential: the
        // word "bearer" in prose, a path and a placeholder are left.
        Rule(#"(?i)(bearer[ \t]{1,16})[A-Za-z0-9_.~+/=-]{16,65536}+"#, "$1[removed]", keptBeforeMark: "$1",
             accepts: looksLikeBearerCredential),
        // Provider keys: sk- and xai- keys are 20 or more characters with a
        // digit, which their look-alikes in code (`sk-toolbar-wrapper`) lack.
        Rule(atStart("sk-|xai-") + #"[A-Za-z0-9_-]{20,512}+"#, "[removed]",
             accepts: { $0.contains { $0.isASCII && $0.isNumber } }),
        Rule(atStart("AIza") + #"[A-Za-z0-9_-]{16,512}+"#, "[removed]"),
    ]
    private static let rules = tokenRules + [
        Rule(#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)+"#, "[email removed]"),
    ]

    /// Whether the value of a match of `bearer <value>` looks like a
    /// credential rather than a word, a path or prose: one with a digit, or
    /// 20 or more characters that are not lowercase words joined by `_` or
    /// `-`; never one that starts like a path or is a lowercase path.
    private static let looksLikeBearerCredential: @Sendable (Substring) -> Bool = { match in
        let value = match.drop { $0 != " " && $0 != "\t" }.drop { $0 == " " || $0 == "\t" }
        guard let first = value.first, !"/.~".contains(first) else { return false }
        let hasDigit = value.contains { $0.isASCII && $0.isNumber }
        let hasUppercase = value.contains { $0.isASCII && $0.isUppercase }
        if value.contains("/") && !hasUppercase { return false }
        if hasDigit { return true }
        let isWords = value.allSatisfy { ($0.isASCII && $0.isLowercase) || $0 == "_" || $0 == "-" }
        return value.count >= 20 && !isWords
    }

    /// `text` with each match of `rule` that it accepts replaced by
    /// `template`.
    private static func apply(_ rule: Rule, to text: String, template: String) -> String {
        // The patterns are constants; a mistake in one fails every test.
        let expression = try! NSRegularExpression(pattern: rule.pattern)
        let range = NSRange(text.startIndex..., in: text)
        guard let accepts = rule.accepts else {
            return expression.stringByReplacingMatches(in: text, range: range, withTemplate: template)
        }
        let source = NSString(string: text)
        var result = ""
        var cursor = 0
        for match in expression.matches(in: text, range: range) {
            guard let found = Range(match.range, in: text), accepts(text[found]) else { continue }
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += expression.replacementString(for: match, in: text, offset: 0, template: template)
            cursor = NSMaxRange(match.range)
        }
        return result + source.substring(from: cursor)
    }

    /// `text` with each credential the token rules know (Leverage tokens,
    /// JWTs, Google access tokens, provider and vendor keys, bearer values,
    /// URL passwords, secret-named values, private keys; not email
    /// addresses) replaced by `mark`: the value whole, or with the text
    /// before it kept (a bearer header's name, a URL's user, a key's name).
    /// For text whose other content must stay as it is, such as a run's
    /// transcript. Running it again on its result changes nothing.
    public static func redactingTokens(in text: String, with mark: String) -> String {
        let mark = NSRegularExpression.escapedTemplate(for: mark)
        var result = text
        for rule in tokenRules {
            result = apply(rule, to: result, template: (rule.keptBeforeMark ?? "") + mark)
        }
        return result
    }

    private static let detailHeaderRules: [Rule] = [
        Rule(#"(?i)((["'])(?:set-cookie|cookie|x-api-key|x-goog-api-key|anthropic-api-key)\2[ \t]{0,16}:[ \t]{0,16}(["']))(?:\\.|(?!\3)[^\\\r\n]){1,65536}+"#,
             "$1[removed]"),
        Rule(#"(?i)(\\"(?:set-cookie|cookie|x-api-key|x-goog-api-key|anthropic-api-key)\\"[ \t]{0,16}:[ \t]{0,16}\\")(?:\\\\(?:\\["\\]|[^\\])|\\[^"\\]|[^\\"\r\n]){1,65536}+"#,
             "$1[removed]"),
        Rule(#"(?i)(?<![A-Za-z0-9_-])((?:set-cookie|cookie)[ \t]{0,16}[:=][ \t]{0,16})(?![ \t]*(?:\[removed\]|[\r\n"'`\\]|$))(?:[^\r\n"'`\\]|\\.){1,65536}+"#,
             "$1[removed]"),
        Rule(#"(?i)(?<![A-Za-z0-9_-])((?:x-api-key|x-goog-api-key|anthropic-api-key)[ \t]{0,16}[:=][ \t]{0,16})(?![ \t]*(?:\[removed\]|[\r\n"'`\\,;\])}]|$))[^\s"'`,;\\\]})]{1,65536}+"#,
             "$1[removed]"),
    ]
    private static let homePathRule = Rule(#"(?<![\w.-])/(Users|home)/([A-Za-z0-9._-]+)"#, "/$1/[removed]")

    /// `text` sanitized for optional display on a failed post-sign-in
    /// credential check: bounded to a prefix window first so huge outputs do
    /// not split redaction or stall matching, stripped of NUL bytes, passed
    /// through `redact`, stripped of cookie and API-key headers plus local
    /// home folder names, trimmed, and capped at `maximumScalars`.
    public static func sanitizeErrorDetail(
        _ text: String, removing secrets: [String] = [], maximumScalars: Int = 1000
    ) -> String? {
        guard maximumScalars > 0 else { return nil }
        let bounded = text.unicodeScalars.count > 24_000
            ? String(text.unicodeScalars.prefix(24_000))
            : text
        var result = bounded.replacingOccurrences(of: "\0", with: "")
        result = redact(result, removing: secrets)
        for rule in detailHeaderRules {
            result = apply(rule, to: result, template: rule.template)
        }
        result = apply(homePathRule, to: result, template: homePathRule.template)
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let scalars = trimmed.unicodeScalars
        guard scalars.count > maximumScalars else { return trimmed }
        return maximumScalars > 1
            ? String(scalars.prefix(maximumScalars - 1)) + "…"
            : "…"
    }

    /// `text` with every token, bearer value, email address and named value
    /// removed.
    public static func redact(_ text: String, removing secrets: [String] = []) -> String {
        var result = text
        for secret in secrets where !secret.isEmpty {
            result = result.replacingOccurrences(of: secret, with: "[removed]")
        }
        for rule in rules {
            result = apply(rule, to: result, template: rule.template)
        }
        return result
    }
}
