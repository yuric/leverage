import Foundation
import Testing

@testable import LeverageKit

// Synthetic fixtures. The PEM headers are assembled at runtime so the push
// scanner's private-key rule stays active for this repository.
fileprivate let pemPrivate = "-----BEGIN " + "PRIVATE KEY-----"
fileprivate let pemRSA = "-----BEGIN " + "RSA PRIVATE KEY-----"

/// What is removed before the Mac side writes a line (plan CL-29, IN-18).
/// Every value here is made up.
@Suite("Redaction")
struct RedactionTests {
    @Test("a token of each kind is removed by its prefix, wherever it is", arguments: [
        ("seat lvs_Q2hhbmdlTWUtTWFkZVVwVG9rZW4tVmFsdWUtMDAx ended", "seat lvs_[removed] ended"),
        ("helper=lvh_bWFkZS11cA_-xyz0123456789ABCDEFGHIJKL.", "helper=lvh_[removed]."),
        ("\"token\":\"lvo_c2Vzc2lvbi1tYWRlLXVw\"", "\"token\":\"lvo_[removed]\""),
    ])
    func tokens(line: String, expected: String) {
        #expect(Redaction.redact(line) == expected)
    }

    @Test("an email address is removed")
    func email() {
        #expect(Redaction.redact("signed in as standin.owner@example.invalid (Org)")
            == "signed in as [email removed] (Org)")
    }

    @Test("a bearer header's value is removed, whatever its shape")
    func bearer() {
        #expect(Redaction.redact("Authorization: Bearer abc.DEF-123/xyz") == "Authorization: Bearer [removed]")
        #expect(Redaction.redact("authorization: bearer opaque") == "authorization: bearer [removed]")
    }

    @Test("a value the caller names is removed too")
    func namedSecrets() {
        #expect(Redaction.redact("password is made-up-pass-1 here", removing: ["made-up-pass-1"])
            == "password is [removed] here")
        #expect(Redaction.redact("nothing", removing: [""]) == "nothing")
    }

    @Test("ordinary text is left as it is")
    func ordinaryText() {
        let line = "run of seat 0b4e started; lvs_ alone is not a token; 2 + 2 = 4"
        #expect(Redaction.redact(line) == line)
    }

    @Test("provider key prefixes redact key-shaped values and preserve short words")
    func providerKeys() {
        // sk- and xai- keys are at least 20 characters with a digit; an
        // AIza key at least 16.
        for (prefix, minimum) in [("sk-", String(repeating: "Z", count: 19) + "1"),
                                  ("xai-", String(repeating: "Z", count: 19) + "1"),
                                  ("AIza", String(repeating: "Z", count: 16))] {
            let key = prefix + "LVRG-TOKEN-000000000001"
            let wasRemoved = Redaction.redact("value=\"\(key)\"") == "value=\"[removed]\""
            let minimumWasRemoved = Redaction.redact(prefix + minimum) == "[removed]"
            let tooShort = prefix + String(minimum.dropFirst())
            let shortWasKept = Redaction.redact(tooShort) == tooShort
            #expect(wasRemoved, "\(prefix)")
            #expect(minimumWasRemoved, "\(prefix)")
            #expect(shortWasKept, "\(prefix)")
        }
        #expect(Redaction.redact("sk-learn is a package") == "sk-learn is a package")
    }
}

@Suite("Log")
struct LogTests {
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func append(_ line: String) { lock.withLock { stored.append(line) } }
        var all: [String] { lock.withLock { stored } }
    }

    @Test("a line has the time, the component, the level and the redacted message")
    func lineShape() {
        let lines = Lines()
        let log = Log(
            component: "helper",
            write: { lines.append($0) },
            now: { Date(timeIntervalSince1970: 1_800_000_000) })

        log.info("started run with lvs_bWFkZS11cC1tYWRlLXVwLW1hZGUtdXA for owner@example.invalid")
        log.error("failed")

        #expect(lines.all == [
            "2027-01-15T08:00:00Z helper info: started run with lvs_[removed] for [email removed]\n",
            "2027-01-15T08:00:00Z helper error: failed\n",
        ])
    }

    @Test("a message spread over several lines stays one line")
    func oneLine() {
        let lines = Lines()
        let log = Log(component: "runner", write: { lines.append($0) }, now: { Date(timeIntervalSince1970: 0) })
        log.warning("first\nsecond\r\nthird")
        #expect(lines.all == ["1970-01-01T00:00:00Z runner warning: first second third\n"])
    }

    @Test("redactingTokens replaces tokens whole, keeps emails and ordinary text")
    func redactingTokens() {
        let line = "a lvh_bWFkZS11cA_-xyz0123456789 b sk-LVRG-TOKEN-000000000001 c Bearer abc.defghijklmnopqrstu "
            + "mail me@example.invalid; sk-learn lvs_ 2 + 2"
        #expect(Redaction.redactingTokens(in: line, with: "[x]")
            == "a [x] b [x] c Bearer [x] mail me@example.invalid; sk-learn lvs_ 2 + 2")
    }

    @Test("a workspace grant and a hosting token are removed; look-alikes are not")
    func grantAndHostingToken() {
        let grant = "lwg_" + String(repeating: "aB3-_", count: 9).prefix(43)
        #expect(Redaction.redact("grant \(grant) used") == "grant lwg_[removed] used")
        #expect(Redaction.redactingTokens(in: "grant \(grant) used", with: "[x]") == "grant [x] used")
        let hosting = "lht2.eyJhIjoxfQ.c2lnLW1hZGUtdXA_-"
        #expect(Redaction.redact("token=\(hosting);") == "token=lht2.[removed];")
        #expect(Redaction.redactingTokens(in: "token=\(hosting);", with: "[x]") == "token=[x];")
        for same in ["lwg_ alone", "lwg_short", "lht2 is a version", "lht2.onlyonepart", "lht2..b", "lht3.a.b"] {
            #expect(Redaction.redact(same) == same, "\(same)")
        }
    }

    // The prefixes api/lib/leverage/tokens.rb PREFIXES defines (seat, helper,
    // owner) and the workspace grant of api/lib/leverage/hosted_account.rb
    // (lwg_ + 43). Hard-coded: Swift tests cannot read the Ruby source, so
    // add a new prefix there to this list and to Redaction.
    @Test("every token prefix the API defines is removed", arguments: ["lvs_", "lvh_", "lvo_", "lwg_"])
    func everyApiPrefix(prefix: String) {
        let token = prefix + String(repeating: "Zz9_-", count: 9).prefix(43)
        #expect(Redaction.redact("x \(token) y") == "x \(prefix)[removed] y")
        #expect(Redaction.redactingTokens(in: "x \(token) y", with: "[x]") == "x [x] y")
    }

    @Test("a JWT and a Google access token are removed; look-alikes are not")
    func loginCredentials() {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dBjftJeZ4CVPmB92K27uhbUJU1p1r_wW1gFWFO"
        #expect(Redaction.redact("access \(jwt) ok") == "access [removed] ok")
        #expect(Redaction.redactingTokens(in: "access \(jwt) ok", with: "[x]") == "access [x] ok")
        let google = "ya29.a0AfH6SMBx-made_up_value0123456789"
        #expect(Redaction.redact("t=\(google);") == "t=[removed];")
        #expect(Redaction.redactingTokens(in: "t=\(google);", with: "[x]") == "t=[x];")
        for same in ["eyJ is a prefix", "eyJhbGci.short.parts", "ya29 is a year", "ya29.short", "ya29:aaaaaaaaaaaaaaaaaaaaaaaa"] {
            #expect(Redaction.redact(same) == same, "\(same)")
        }
    }

    @Test("the word bearer in prose is left; a bearer credential is removed")
    func bearerProse() {
        for prose in ["send it as a bearer token", "Bearer authentication is used", "the bearer of this note"] {
            #expect(Redaction.redact(prose) == prose, "\(prose)")
            #expect(Redaction.redactingTokens(in: prose, with: "[x]") == prose, "\(prose)")
        }
        #expect(Redaction.redact("curl -H 'x: Bearer abcdefghij0123456789'")
            == "curl -H 'x: Bearer [removed]'")
        #expect(Redaction.redactingTokens(in: "Bearer abcdefghij0123456789;", with: "[x]") == "Bearer [x];")
    }

    private func both(_ line: String, _ logged: String, _ transcript: String,
                      sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(Redaction.redact(line) == logged, sourceLocation: sourceLocation)
        #expect(Redaction.redactingTokens(in: line, with: "[x]") == transcript, sourceLocation: sourceLocation)
    }

    private func untouched(_ lines: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        for line in lines {
            #expect(Redaction.redact(line) == line, "\(line)", sourceLocation: sourceLocation)
            #expect(Redaction.redactingTokens(in: line, with: "[x]") == line, "\(line)", sourceLocation: sourceLocation)
        }
    }

    @Test("an Authorization header's value is removed in JSON and dictionary forms, whatever its length")
    func headerForms() {
        both(#"{"authorization": "Bearer x"}"#, #"{"authorization": "Bearer [removed]"}"#,
             #"{"authorization": "Bearer [x]"}"#)
        both(#"["Authorization": "Bearer x"]"#, #"["Authorization": "Bearer [removed]"]"#,
             #"["Authorization": "Bearer [x]"]"#)
        both(#"Authorization: Bearer x"#, #"Authorization: Bearer [removed]"#, #"Authorization: Bearer [x]"#)
    }

    @Test("a refresh token, client secret and the like in a credentials file keep their key and lose the value")
    func credentialFileValues() {
        let codex = #"{"tokens": {"id_token": "made-up-id-token-0001", "access_token": "made-up-access-0001", "refresh_token": "rt_made-up-refresh-0001", "account_id": "acct-1"}}"#
        both(codex,
             #"{"tokens": {"id_token": "[removed]", "access_token": "[removed]", "refresh_token": "[removed]", "account_id": "acct-1"}}"#,
             #"{"tokens": {"id_token": "[x]", "access_token": "[x]", "refresh_token": "[x]", "account_id": "acct-1"}}"#)
        let gcloud = #"{"client_id": "made-up.apps.example.invalid", "client_secret": "d-madeUpSecret0001", "refresh_token": "1//0made-up-refresh-token", "type": "authorized_user"}"#
        both(gcloud,
             #"{"client_id": "made-up.apps.example.invalid", "client_secret": "[removed]", "refresh_token": "[removed]", "type": "authorized_user"}"#,
             #"{"client_id": "made-up.apps.example.invalid", "client_secret": "[x]", "refresh_token": "[x]", "type": "authorized_user"}"#)
        both(#"{"password": "hunter2"}"#, #"{"password": "[removed]"}"#, #"{"password": "[x]"}"#)
        both(#"{"device_token": "made-up-device-token"}"#, #"{"device_token": "[removed]"}"#, #"{"device_token": "[x]"}"#)
        untouched([#"{"password": ""}"#, #"{"refresh_token": null}"#, "the refresh_token is stored elsewhere"])
    }

    @Test("GitHub, npm and AWS key id tokens are removed; look-alikes are not")
    func vendorTokens() {
        let ghp = "ghp_" + String(repeating: "aB3", count: 12)
        both("t \(ghp) u", "t [removed] u", "t [x] u")
        let pat = "github_pat_" + String(repeating: "aB_3", count: 8)
        both("t \(pat) u", "t [removed] u", "t [x] u")
        let npm = "npm_" + String(repeating: "aB3", count: 12)
        both("t \(npm) u", "t [removed] u", "t [x] u")
        both("id AKIAABCDEFGHIJKLMNOP and ASIA0123456789ABCDEF.", "id [removed] and [removed].", "id [x] and [x].")
        untouched(["ghp_short", "ghx_" + String(repeating: "a", count: 36), "github_pat_short",
                   "npm_install ran", "npm_config_cache=/tmp", "npm_" + String(repeating: "a", count: 20),
                   "AKIAIOSFODNN7EXAMPL", "akiaabcdefghijklmnop", "ASIA is a region"])
    }

    @Test("a password in a URL is removed; the scheme, user and host stay")
    func urlPassword() {
        both("postgres://app:s3cretpass@db.example.invalid:5432/x",
             "postgres://app:[removed]@db.example.invalid:5432/x", "postgres://app:[x]@db.example.invalid:5432/x")
        untouched(["http://example.invalid:8080/path", "https://host.example.invalid/a:b",
                   "see http://host:80/a@b"])
    }

    @Test("a PEM private key block is removed whole")
    func pemBlock() {
        let pem = "\(pemPrivate)\nTUFERS1VUC1LRVk=\nbWFkZS11cA==\n-----END PRIVATE KEY-----"
        both("key:\n\(pem)\nafter", "key:\n[removed]\nafter", "key:\n[x]\nafter")
        both("\(pemRSA)\nQUJD\n-----END RSA PRIVATE KEY-----", "[removed]", "[x]")
        untouched(["-----BEGIN CERTIFICATE-----\nQUJD\n-----END CERTIFICATE-----", "\(pemPrivate) alone"])
    }

    @Test("a hosting token with segments up to 512 characters is removed whole")
    func longHostingToken() {
        let token = "lht2." + String(repeating: "a", count: 500) + "." + String(repeating: "b", count: 100)
        both("x \(token) y", "x lht2.[removed] y", "x [x] y")
    }

    @Test("a Leverage token directly after other word characters, such as an ANSI colour code, is removed")
    func tokenAfterWordCharacters() {
        let token = "lvs_" + String(repeating: "aB3-_", count: 9).prefix(43)
        both("\u{1B}[31m\(token)\u{1B}[0m", "\u{1B}[31mlvs_[removed]\u{1B}[0m", "\u{1B}[31m[x]\u{1B}[0m")
        both("\n\(token)\n", "\nlvs_[removed]\n", "\n[x]\n")
        untouched(["lvs_ alone", "lvs_short", "lvx_" + String(repeating: "a", count: 43)])
    }

    @Test("error details redact secrets, headers and home folders within a bounded window")
    func sanitizeErrorDetail() throws {
        // Empty / whitespace / NUL-only returns nil.
        #expect(Redaction.sanitizeErrorDetail(" \n\t\0 ") == nil)
        #expect(Redaction.sanitizeErrorDetail("", maximumScalars: 0) == nil)

        // NUL bytes stripped, headers stripped (plain & JSON, case-insensitive), home paths stripped,
        // email & tokens stripped, explicit secrets stripped, and example.com/home/... untouched.
        let sample = """
          Error\0 at /Users/someone-made-up/.codex/auth.json and /home/made-up/work \
        for https://example.com/Users/someone-made-up/docs
        Cookie: session=made-up-cookie; theme=dark
        Set-Cookie: sid=made-up-sid; Path=/; HttpOnly
        x-api-key: made-up-x-api-key
        X-Goog-Api-Key=made-up-goog-key
        AnThRoPiC-aPi-KeY: made-up-anthropic-key
        {"cookie": "json-cookie", "x-api-key": "json-key"}
        Bearer madeUpBearerToken0001 user@example.invalid secret-folder-value
        """
        let sanitized = try #require(Redaction.sanitizeErrorDetail(sample, removing: ["secret-folder-value"]))
        #expect(!sanitized.contains("\0"))
        #expect(sanitized.contains("/Users/[removed]/.codex/auth.json"))
        #expect(sanitized.contains("/home/[removed]/work"))
        #expect(sanitized.contains("https://example.com/Users/someone-made-up/docs"))
        #expect(!sanitized.contains("made-up-cookie"))
        #expect(!sanitized.contains("made-up-sid"))
        #expect(!sanitized.contains("made-up-x-api-key"))
        #expect(!sanitized.contains("made-up-goog-key"))
        #expect(!sanitized.contains("made-up-anthropic-key"))
        #expect(!sanitized.contains("json-cookie"))
        #expect(!sanitized.contains("json-key"))
        #expect(!sanitized.contains("madeUpBearerToken0001"))
        #expect(!sanitized.contains("user@example.invalid"))
        #expect(!sanitized.contains("secret-folder-value"))

        // Truncates at maximumScalars with an ellipsis, fitting within the limit.
        let long = String(repeating: "a", count: 1200)
        let truncated = try #require(Redaction.sanitizeErrorDetail(long, maximumScalars: 1000))
        #expect(truncated.unicodeScalars.count == 1000)
        #expect(truncated.hasSuffix("…"))

        // Huge output past 24,000 scalars still catches tokens in the first window and drops late noise.
        let huge = "Authorization: Bearer tokenBeforeCut001\n" + String(repeating: "b", count: 30_000)
        let hugeSanitized = try #require(Redaction.sanitizeErrorDetail(huge))
        #expect(!hugeSanitized.contains("tokenBeforeCut001"))
        #expect(hugeSanitized.unicodeScalars.count <= 1000)

        // Unquoted header keys with quoted values & RFC 6265 quoted cookie values.
        let quotedHeaders = #"""
        x-api-key: "rawSecret123"
        x-api-key='rawSecret456'
        Cookie: "session=superSecret123; theme=dark"
        Cookie: session="rfc6265Secret"; Path=/; Secure
        Set-Cookie: sid="setCookieSecret789"; HttpOnly; SameSite=Lax
        {"msg": "Cookie: k=\"escapedSecret\"; Path=/", "ok": true}
        """#
        let sanitizedHeaders = try #require(Redaction.sanitizeErrorDetail(quotedHeaders))
        for leaked in ["rawSecret123", "rawSecret456", "superSecret123", "rfc6265Secret", "setCookieSecret789", "escapedSecret"] {
            #expect(!sanitizedHeaders.contains(leaked), "leaked \(leaked) in \(sanitizedHeaders)")
        }
        #expect(sanitizedHeaders.contains(#""ok": true"#))
        #expect(Redaction.sanitizeErrorDetail(sanitizedHeaders) == sanitizedHeaders)

        // Non-Bearer Authorization, Proxy-Authorization, and quoted Bearer headers.
        let authCases = [
            (#"Authorization: Bearer "mySecretToken123""#, "mySecretToken123"),
            ("Authorization: Bearer 'mySingleToken123'", "mySingleToken123"),
            (#"{"authorization": "Bearer \"jsonEscapedBearer\""}"#, "jsonEscapedBearer"),
            ("Authorization: Basic dXNlcjpwYXNz", "dXNlcjpwYXNz"),
            ("Proxy-Authorization: Basic cHJveHk6cGFzcw==", "cHJveHk6cGFzcw=="),
            ("Authorization: Token opaqueToken999", "opaqueToken999"),
            ("Authorization: ApiKey apiKeySecret888", "apiKeySecret888"),
            (#"Authorization: Digest username="alice", response="deadbeef1234""#, "deadbeef1234"),
            (#"{"Proxy-Authorization": "Basic dXNlcjpwYXNz"}"#, "dXNlcjpwYXNz"),
        ]
        for (input, secret) in authCases {
            let clean = try #require(Redaction.sanitizeErrorDetail(input))
            #expect(!clean.contains(secret), "leaked \(secret) from \(input): \(clean)")
            #expect(Redaction.sanitizeErrorDetail(clean) == clean)
            #expect(Redaction.redact(clean) == clean)
        }

        for key in ["X-Amz-Signature", "signature", "sig", "credential", "session"] {
            let link = "https://example.invalid/?\(key)=private-value&view=full"
            let cleaned = Redaction.redactingTokens(in: link, with: "[omitted]")
            #expect(!cleaned.contains("private-value"))
            #expect(cleaned.contains("view=full"))
        }
        // URL query parameter secrets across sensitive keys, while preserving benign params.
        let urlInput = "GET https://api.example.invalid/v1?key=AIzaUrlKey1&api_key=val2&apikey=val3"
            + "&token=val4&access_token=val5&client_secret=val6&secret=val7&password=val8&auth=val9&model=gpt-5"
        let cleanUrl = try #require(Redaction.sanitizeErrorDetail(urlInput))
        for secret in ["AIzaUrlKey1", "val2", "val3", "val4", "val5", "val6", "val7", "val8", "val9"] {
            #expect(!cleanUrl.contains(secret), "leaked query param \(secret) in \(cleanUrl)")
        }
        #expect(cleanUrl.contains("model=gpt-5"))
        #expect(Redaction.sanitizeErrorDetail(cleanUrl) == cleanUrl)

        // JSON-escaped home paths & usernames containing spaces via pathSecrets.
        let escapedHome = #"{"error":"failed at \/Users\/alice\/.codex\/auth and \/home\/bob\/work for https:\/\/example.invalid\/Users\/alice\/docs"}"#
        let cleanEscapedHome = try #require(Redaction.sanitizeErrorDetail(escapedHome))
        #expect(!cleanEscapedHome.contains(#"at \/Users\/alice"#))
        #expect(!cleanEscapedHome.contains(#"\/home\/bob"#))
        #expect(cleanEscapedHome.contains(#"\/Users\/[removed]\/.codex"#))
        #expect(cleanEscapedHome.contains(#"\/home\/[removed]\/work"#))
        #expect(cleanEscapedHome.contains(#"https:\/\/example.invalid\/Users\/alice\/docs"#))

        let spacedPaths = Redaction.pathSecrets(["/Users/made-up user", "/"])
        let spacedInput = #"error in /Users/made-up user/.config and "\/Users\/made-up user\/cache""#
        let cleanSpaced = try #require(Redaction.sanitizeErrorDetail(spacedInput, removing: spacedPaths))
        #expect(!cleanSpaced.contains("made-up user"))
    }

    @Test("sanitizeErrorDetail and email redaction avoid quadratic ReDoS on 24k adversarial strings")
    func sanitizeErrorDetailNoReDoS() throws {
        let clock = ContinuousClock()
        let plainLong = String(repeating: "a", count: 24_000)
        let dottedAt = String(repeating: "a.b-", count: 5_000) + "@foo"
        let manyAts = String(repeating: "a@", count: 12_000)
        for sample in [plainLong, dottedAt, manyAts] {
            let elapsed = clock.measure {
                _ = Redaction.sanitizeErrorDetail(sample)
                _ = Redaction.redact(sample)
            }
            #expect(elapsed < .milliseconds(500), "took \(elapsed) for length \(sample.count)")
        }
    }

    @Test("HelperCheckProgress and HelperCheckResult omit nil detail and round-trip present detail")
    func helperCheckDetailJSON() throws {
        let encoder = LeverageJSON.encoder()
        let decoder = LeverageJSON.decoder()

        let nilProgress = HelperCheckProgress(check: .testPrompt, state: .failed, failure: .noAnswer)
        let nilProgressJSON = String(decoding: try encoder.encode(nilProgress), as: UTF8.self)
        #expect(!nilProgressJSON.contains("\"detail\""))
        #expect(try decoder.decode(HelperCheckProgress.self, from: Data(nilProgressJSON.utf8)) == nilProgress)

        let withDetailProgress = HelperCheckProgress(
            check: .testPrompt, state: .failed, failure: .noAnswer, detail: "Rate limit")
        let progressData = try encoder.encode(withDetailProgress)
        #expect(String(decoding: progressData, as: UTF8.self).contains("\"detail\":\"Rate limit\""))
        #expect(try decoder.decode(HelperCheckProgress.self, from: progressData) == withDetailProgress)

        let nilResult = HelperCheckResult(check: .tokenWorks, passed: false, failure: .rejected)
        let nilResultJSON = String(decoding: try encoder.encode(nilResult), as: UTF8.self)
        #expect(!nilResultJSON.contains("\"detail\""))
        #expect(try decoder.decode(HelperCheckResult.self, from: Data(nilResultJSON.utf8)) == nilResult)

        let withDetailResult = HelperCheckResult(
            check: .tokenWorks, passed: false, failure: .rejected, detail: "HTTP 401: Unauthorized")
        let resultData = try encoder.encode(withDetailResult)
        #expect(String(decoding: resultData, as: UTF8.self).contains("\"detail\":\"HTTP 401: Unauthorized\""))
        #expect(try decoder.decode(HelperCheckResult.self, from: resultData) == withDetailResult)
    }

    @Test("redactSensitiveText prevents ANSI CSI and NUL boundary-gluing while catching split tokens in linear time")
    func boundaryGluingAndSplitTokens() {
        let skToken = "sk-" + String(repeating: "Z", count: 19) + "1"
        let xaiToken = "xai-" + String(repeating: "Z", count: 19) + "1"
        let googleKey = "AIza" + "SyA1234567890" + "12345"
        let npmKey = "npm_" + String(repeating: "a", count: 36)
        let awsKey = "AKIA" + "ABCDEFGHIJKLMNOP"
        let apiHeader = "x-api-" + "key: rawSecret123"
        let basicAuth = "Authorization: " + "Basic " + "dXNlcj" + "pwYXNz"

        let cases: [(input: String, forbidden: [String], expected: String?)] = [
            ("Model\u{001B}[31m" + xaiToken, [xaiToken], "Model[removed]"),
            ("Model\u{001B}[0m" + xaiToken, [xaiToken], "Model[removed]"),
            ("Model\u{001B}[31m" + skToken, [skToken], "Model[removed]"),
            ("Model\0" + xaiToken, [xaiToken], "Model[removed]"),
            ("Model\u{001B}[31m" + googleKey, [googleKey], "Model[removed]"),
            ("Model\u{001B}[31m" + npmKey, [npmKey], "Model[removed]"),
            ("Model\u{001B}[31m" + awsKey, [awsKey], "Model[removed]"),
            ("foo\u{001B}[31m/Users/made-up/work", ["made-up"], "foo/Users/[removed]/work"),
            ("foo\u{001B}[31m" + apiHeader, ["rawSecret123"], "foox-api-key: [removed]"),
            ("foo\u{001B}[31m" + basicAuth, ["dXNlcj" + "pwYXNz"], "fooAuthorization: Basic [removed]"),
            ("foo\0" + skToken, [skToken], "foo[removed]"),
            ("foo\0/Users/made-up/work", ["made-up"], "foo/Users/[removed]/work"),
            ("foo\0" + apiHeader, ["rawSecret123"], "foox-api-key: [removed]"),
            ("sk-\u{001B}[31m" + String(repeating: "Z", count: 19) + "1", [skToken], "[removed]"),
            ("/Users\0/made-up/work", ["made-up"], "/Users/[removed]/work"),
            ("foo \u{001B}[31mperson@example.invalid", ["person@example.invalid"], "foo [email removed]"),
        ]
        for entry in cases {
            let clean = Redaction.redactSensitiveText(
                entry.input, includeEmails: true, strippingControls: true, preservingNewlines: false)
            for secret in entry.forbidden {
                #expect(!clean.contains(secret), "leaked \(secret) in \(clean)")
            }
            if let expected = entry.expected {
                #expect(clean == expected, "for \(entry.input)")
            }
        }

        let errorDetail = Redaction.sanitizeErrorDetail("foo\0" + apiHeader)
        #expect(errorDetail == "foox-api-key: [removed]")

        let noisy24k = String(repeating: "a\u{001B}[31mb\0", count: 2_600) + xaiToken
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            let result = Redaction.redactSensitiveText(
                noisy24k, includeEmails: true, strippingControls: true, preservingNewlines: false)
            #expect(!result.contains(xaiToken))
        }
        #expect(elapsed < .milliseconds(100), "took \(elapsed)")
    }
}
