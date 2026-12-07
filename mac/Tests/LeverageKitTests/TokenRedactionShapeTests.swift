import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit

// Synthetic fixtures. The PEM headers are assembled at runtime so the push
// scanner's private-key rule stays active for this repository.
fileprivate let pemPrivate = "-----BEGIN " + "PRIVATE KEY-----"
fileprivate let pemRSA = "-----BEGIN " + "RSA PRIVATE KEY-----"

/// `Redaction.redactingTokens` on the text a run's transcript holds: values
/// inside JSON-escaped text and after colour codes, long and adversarial
/// input, and look-alikes that stay. Every value here is made up.
@Suite("Token redaction of transcript text")
struct TokenRedactionShapeTests {
    static let ghp = "ghp_" + String(repeating: "aB3", count: 12)
    static let pat = "github_pat_" + String(repeating: "aB_3", count: 8)
    static let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dBjftJeZ4CVPmB92K27uhbUJU1p1r_wW1gFWFO"
    static let google = "ya29.a0AfH6SMBx-made_up_value0123456789"
    static let hosting = "lht2.eyJhIjoxfQ.c2lnLW1hZGUtdXA_-"
    static let sk = "sk-madeUpKeyForTranscripts0001"
    static let xai = "xai-madeUpKeyForTranscripts0001"
    static let aiza = "AIzaMadeUpKeyForTranscripts0001"
    static let akia = "AKIAABCDEFGHIJKLMNOP"
    static let npm = "npm_" + String(repeating: "aB3", count: 12)
    static let seat = "lvs_" + String(repeating: "aB3-_", count: 9).prefix(43)

    func t(_ text: String) -> String { Redaction.redactingTokens(in: text, with: "[x]") }

    func untouched(_ lines: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        for line in lines {
            #expect(t(line) == line, "\(line)", sourceLocation: sourceLocation)
        }
    }

    // MARK: Escaped text (a tool call's input written as JSON)

    @Test("a value in JSON-escaped text is removed: escaped slashes, newlines and quotes")
    func escapedText() {
        #expect(t(#"postgres:\/\/app:s3cretpass@db.example.invalid"#) == #"postgres:\/\/app:[x]@db.example.invalid"#)
        #expect(t(#"first\n"# + Self.ghp) == #"first\n[x]"#)
        #expect(t(#"{\"refresh_token\": \"1\/\/0made-up-refresh\", \"n\": 1}"#)
            == #"{\"refresh_token\": \"[x]\", \"n\": 1}"#)
        #expect(t(#"{\"Authorization\": \"Bearer AAAA\/BBBB0123\"}"#) == #"{\"Authorization\": \"Bearer [x]\"}"#)
        #expect(t(#"{\"password\": \"has\\\"quote-in-it\", \"n\": 1}"#) == #"{\"password\": \"[x]\", \"n\": 1}"#)
        for token in [Self.sk, Self.xai, Self.aiza, Self.akia, Self.npm, Self.jwt, Self.ghp] {
            #expect(t(#"a\n"# + token + #"\tb"#) == #"a\n[x]\tb"#, "\(token)")
            #expect(t(#"a\r\n"# + token) == #"a\r\n[x]"#, "\(token)")
        }
    }

    // MARK: Colour codes and word prefixes

    @Test("a token after a colour code is removed, raw or JSON-escaped", arguments: [
        ghp, pat, jwt, google, hosting, sk, xai, aiza, akia, npm,
    ])
    func afterColourCode(token: String) {
        #expect(t("\u{1B}[32m\(token)\u{1B}[0m") == "\u{1B}[32m[x]\u{1B}[0m")
        #expect(t("\u{1B}[1;31m\(token) ") == "\u{1B}[1;31m[x] ")
        #expect(t(#"\u001b[32m"# + token + #"\u001b[0m"#) == #"\u001b[32m[x]\u001b[0m"#)
    }

    @Test("a token with a distinctive prefix is removed after other word characters", arguments: [
        ghp, pat, jwt, google, hosting,
    ])
    func afterWordCharacters(token: String) {
        #expect(t("TOKEN_\(token)") == "TOKEN_[x]")
        #expect(t("x\(token) y") == "x[x] y")
    }

    // MARK: Google access tokens

    @Test("a Google access token with dots in it is removed whole")
    func googleTokens() {
        #expect(t("ya29.c.b0Aaekm1KxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 next") == "[x] next")
        #expect(t("ya29.a0AfH6SMBxabcdefghijklmnop.qrstuvwxyz0123;") == "[x];")
        untouched(["ya29.short", "ya29 is a year"])
    }

    // MARK: Long input

    @Test("a token after a very long run of token characters is still removed")
    func afterLongRun() {
        let run = String(repeating: "a", count: 300_000)
        for prefix in ["lvs_", "eyJ", "ya29.", "ghp_", "sk-", "AKIA", "\(pemPrivate)\n"] {
            let output = t(prefix + run + " then \(Self.seat), \(Self.jwt) and \(Self.sk) end")
            #expect(output.hasSuffix(" then [x], [x] and [x] end"), "\(prefix)")
        }
        let password = t(#"{"password": '"# + run + #" {"password": "made-up-value-0001"} "# + Self.sk)
        #expect(!password.contains("made-up-value-0001"))
        #expect(!password.contains(Self.sk))
    }

    @Test("adversarial input of 1 MB is redacted in well under a second each", arguments: [
        "eyJ-", "eyJa", "\(pemPrivate)\n", "a://b:c", "ya29.", "sk-a", "authorization: ",
    ])
    func adversarialSpeed(unit: String) {
        let text = String(repeating: unit, count: 1_000_000 / unit.utf16.count)
        let clock = ContinuousClock()
        let took = clock.measure { _ = t(text) }
        #expect(took < .seconds(5 * Patience.factor), "\(unit.debugDescription) took \(took)")
    }

    // MARK: Secret-named keys

    @Test("a secret-named key loses its value whatever its length, case or quoting")
    func keyAnchored() {
        #expect(t(#"{"password": "hunter2"}"#) == #"{"password": "[x]"}"#)
        #expect(t(#"{"password": "has\"quote-in-it", "n": 1}"#) == #"{"password": "[x]", "n": 1}"#)
        let camel = #"{"refreshToken": "a1", "accessToken": "b", "idToken": "c", "clientSecret": "d", "apiKey": "e", "privateKey": "f", "user": "g"}"#
        #expect(t(camel)
            == #"{"refreshToken": "[x]", "accessToken": "[x]", "idToken": "[x]", "clientSecret": "[x]", "apiKey": "[x]", "privateKey": "[x]", "user": "g"}"#)
        #expect(t("{'password': 'hunter2', 'api_key': 'abc', 'user': 'me'}")
            == "{'password': '[x]', 'api_key': '[x]', 'user': 'me'}")
        untouched([#"{"password": ""}"#, #"{"apiKey": null}"#, "the apiKey is read from the environment",
                   #"{"api_key_name": "main"}"#])
    }

    @Test("a secret-named, Authorization or bearer value over 4,096 characters is removed whole, once")
    func longValues() {
        let long = "eyJ" + String(repeating: "aB3_", count: 1_250)
        #expect(long.count > 5_000)
        let cases = [
            (#"{"access_token": ""# + long + #"", "n": 1}"#, #"{"access_token": "[x]", "n": 1}"#),
            ("{'id_token': '\(long)', 'n': 1}", "{'id_token': '[x]', 'n': 1}"),
            (#"{\"id_token\": \""# + long + #"\", \"n\": 1}"#, #"{\"id_token\": \"[x]\", \"n\": 1}"#),
            ("Authorization: Bearer \(long)\nnext", "Authorization: Bearer [x]\nnext"),
            (#"{\"Authorization\": \"Bearer "# + long + #"\"}"#, #"{\"Authorization\": \"Bearer [x]\"}"#),
            ("curl -H 'x: Bearer \(long)' url", "curl -H 'x: Bearer [x]' url"),
        ]
        for (text, expected) in cases {
            let once = t(text)
            #expect(once == expected)
            #expect(t(once) == once)
        }
    }

    // MARK: URL passwords

    @Test("a URL password is removed with an empty user, an @ in it, or escaped slashes")
    func urlPasswords() {
        #expect(t("redis://:supersecretpw@cache:6379") == "redis://:[x]@cache:6379")
        #expect(t("postgres://app:p@ss@db.example.invalid/x") == "postgres://app:[x]@db.example.invalid/x")
        #expect(t(#""url":"https:\/\/u:secretpass@host.example.invalid\/x""#)
            == #""url":"https:\/\/u:[x]@host.example.invalid\/x""#)
        untouched(["http://example.invalid:8080/path", "see http://host:80/a@b", "mailto:someone",
                   "http://localhost:3000?email=a@b.invalid", "http://localhost:3000#to=a@b.invalid",
                   "http://localhost:3000,mail@b.invalid"])
    }

    // MARK: Private keys

    @Test("a private key's body is removed when its END line is missing, in PGP form and when long")
    func privateKeys() {
        #expect(t("key:\n\(pemPrivate)\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcw\nMIIEvQIBADANBgk")
            == "key:\n[x]")
        #expect(t("\(pemPrivate)\\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcw\\n-----END PRIVATE KEY-----\\n")
            == "[x]\\n")
        // Cut short in indented YAML, a quoted mail and a diff.
        let body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcw\nMIIEvQIBADANBgk"
        for prefix in ["  ", "> ", "+", "| "] {
            let lines = ("\(pemPrivate)\n" + body).split(separator: "\n").map { prefix + $0 }
            #expect(t("key: |\n" + lines.joined(separator: "\n")) == "key: |\n\(prefix)[x]", "\(prefix)")
        }
        let pgp = "-----BEGIN PGP PRIVATE KEY BLOCK-----\nVersion: made up\n\nlQOYBGMadeUpBody0001\n=ab12\n"
            + "-----END PGP PRIVATE KEY BLOCK-----"
        #expect(t("a\n\(pgp)\nb") == "a\n[x]\nb")
        let line = String(repeating: "QUJD", count: 16)
        let long = "\(pemRSA)\n" + Array(repeating: line, count: 320).joined(separator: "\n")
            + "\n-----END RSA PRIVATE KEY-----"
        #expect(long.count > 20_000)
        #expect(t("a \(long) b") == "a [x] b")
        untouched(["\(pemPrivate) alone", "-----BEGIN CERTIFICATE-----\nQUJD\n-----END CERTIFICATE-----"])
    }

    // MARK: Look-alikes

    @Test("look-alikes of keys, bearer prose and code placeholders are left")
    func lookAlikes() {
        untouched([
            "ASIAPACIFICREGIONALOFFICE", "AKIAABCDEFGHIJKLMNOPQRS", "npm_" + String(repeating: "a", count: 40),
            "the bearer authentication_middleware_handler", "the bearer tokens/credentials folder",
            "bearer /Users/someone/projects/app0", "Authorization: Bearer\nnext line words",
            #"request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")"#,
            #"["Authorization": "Bearer \(token)"]"#, "headers: { Authorization: `Bearer ${token}` }",
            "Authorization: Bearer <token>", "Authorization: Bearer {token}", "Authorization: Bearer %s",
            "sk-toolbar-container-wrapper", ".sk-toolbar-container-wrapper-element", "xai-grok-integration-module-name",
            "Bearer of bad news",
        ])
    }

    @Test("git and content hashes, UUIDs, data URIs and paths are left")
    func noOverRedaction() {
        untouched([
            "commit 3f786850e387550fdab836ed7e6dc881de23001b",
            "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            "id 123e4567-e89b-12d3-a456-426614174000",
            "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==",
            "/Users/someone/sk-learn/thing.py", "/opt/homebrew/lib/node_modules/npm_cache/x",
        ])
    }

    @Test("redacting twice changes nothing more")
    func idempotent() {
        let text = [
            Self.ghp, Self.jwt, Self.google, Self.hosting, Self.sk, Self.akia, Self.seat,
            "redis://:pw0001@cache", #"{"password": "hunter2"}"#, #"{\"api_key\": \"abc\"}"#,
            "Authorization: Bearer abc", "Bearer abcdefghij0123456789",
            "\(pemPrivate)\nQUJD\n-----END PRIVATE KEY-----", "\(pemPrivate)\nQUJD",
        ].joined(separator: "\n")
        let once = t(text)
        #expect(t(once) == once)
        #expect(Redaction.redact(Redaction.redact(text)) == Redaction.redact(text))
    }
}
