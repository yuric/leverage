import Foundation
import Testing

@testable import LeverageKit

@Suite("Local helper message")
struct LocalHelperMessageTests {
    private let credentialID = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!
    private let madeUpToken = "sk-LVRG-TOKEN-000000000001-for-tests"

    @Test("version 2 token and version 1 forget messages each encode as one JSON object and decode")
    func roundTrips() throws {
        let token = madeUpToken + "\"\\\n\r"
        let grantLine = try LocalHelperMessage.token(credentialID: credentialID, provider: .openrouter, token: token).encodeLine()
        let forgetLine = try LocalHelperMessage.forget(credentialID: credentialID).encodeLine()

        let grantWireFormatMatches = matchesWireFormat(grantLine, kind: "token", token: token)
        #expect(grantWireFormatMatches)
        #expect(matchesWireFormat(forgetLine, kind: "forget", token: nil))
        let grantMatches: Bool
        if case .token(let id, let provider, let decodedToken) = try LocalHelperMessage.decodeLine(grantLine) {
            grantMatches = id == credentialID && provider == .openrouter && decodedToken == token
        } else {
            grantMatches = false
        }
        #expect(grantMatches)
        guard case .forget(let id) = try LocalHelperMessage.decodeLine(forgetLine) else {
            Issue.record("the forget line returned the wrong message kind")
            return
        }
        #expect(id == credentialID)
    }

    private func matchesWireFormat(_ line: Data, kind: String, token: String?) -> Bool {
        guard !line.contains(0x0A), !line.contains(0x0D),
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return false
        }
        let fields = token == nil ? ["version", "kind", "credential_id"] : ["version", "kind", "credential_id", "provider", "token"]
        return Set(object.keys) == Set(fields) && object["version"] as? Int == (token == nil ? 1 : 2)
            && object["kind"] as? String == kind
            && (object["credential_id"] as? String).flatMap(UUID.init(uuidString:)) == credentialID
            && object["provider"] as? String == (token == nil ? nil : "openrouter")
            && object["token"] as? String == token
    }

    @Test("the helper token message is a version 1 JSON line with only its token, and decodes back")
    func helperTokenRoundTrips() throws {
        let token = "lvh_madeUpHelperTokenForTestsOnly0000"
        let line = try LocalHelperMessage.helperToken(token: token).encodeLine()

        #expect(!line.contains(0x0A) && !line.contains(0x0D))
        let object = try #require((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])
        #expect(Set(object.keys) == ["version", "kind", "token"])
        #expect(object["version"] as? Int == 1)
        #expect(object["kind"] as? String == "helper_token")
        guard case .helperToken(let decoded) = try LocalHelperMessage.decodeLine(line) else {
            Issue.record("the helper token line returned the wrong message kind")
            return
        }
        #expect(decoded == token)

        #expect(throws: LocalHelperMessage.CodingError.invalidLine) {
            try LocalHelperMessage.helperToken(token: "").encodeLine()
        }
        for refused in [
            #"{"version":1,"kind":"helper_token"}"#,
            #"{"version":1,"kind":"helper_token","token":""}"#,
            #"{"version":2,"kind":"helper_token","token":"\#(token)"}"#,
            #"{"version":1,"kind":"helper_token","token":"\#(token)","credential_id":"\#(credentialID)"}"#,
        ] {
            #expect(refuses(Data(refused.utf8)), "\(refused)")
        }

        let message = LocalHelperMessage.helperToken(token: token)
        var dumped = ""
        dump(message, to: &dumped)
        for text in [String(describing: message), String(reflecting: message), dumped] {
            #expect(!text.contains(token) && text.contains("helper_token"), "\(text)")
        }
    }

    @Test("unknown kinds, wrong versions, missing fields and invalid JSON are refused")
    func invalidLines() throws {
        let lines = [
            #"{"version":1,"kind":"other","credential_id":"\#(credentialID)"}"#,
            #"{"version":2,"kind":"forget","credential_id":"\#(credentialID)"}"#,
            #"{"version":1,"kind":"token","credential_id":"\#(credentialID)"}"#,
            #"{"version":1,"kind":"forget"}"#,
            #"{"version":1,"kind":"forget","credential_id":"made-up-id"}"#,
            #"{"kind":"forget","credential_id":"\#(credentialID)"}"#,
            #"{"version":1,"credential_id":"\#(credentialID)"}"#,
            #"{"version":"1","kind":"forget","credential_id":"\#(credentialID)"}"#,
            #"{"version":1,"kind":"token","credential_id":"\#(credentialID)","token":false}"#,
            #"{"version":1,"kind":"token","credential_id":"\#(credentialID)","token":"\#(madeUpToken)"}"#,
            #"{"version":1,"kind":"token","credential_id":"\#(credentialID)","token":"\#(madeUpToken)","provider":"openrouter"}"#,
            #"{"version":2,"kind":"token","credential_id":"\#(credentialID)","token":"\#(madeUpToken)"}"#,
            #"{"version":2,"kind":"token","credential_id":"\#(credentialID)","token":"\#(madeUpToken)","provider":"codex"}"#,
            "not JSON",
        ]
        for line in lines {
            let refused = refuses(Data(line.utf8))
            #expect(refused)
        }
        let valid = try LocalHelperMessage.forget(credentialID: credentialID).encodeLine()
        #expect(refuses(valid + Data([0x0A])))
        #expect(refuses(valid + Data([0x0D])))
        #expect(refuses(valid + Data([0x0A]) + valid))
    }

    private func refuses(_ line: Data) -> Bool {
        do {
            _ = try LocalHelperMessage.decodeLine(line)
            return false
        } catch {
            return error as? LocalHelperMessage.CodingError == .invalidLine
        }
    }

    @Test("descriptions, dumps and reflection show the kind and id and remove the token")
    func safelyPrintable() {
        let message = LocalHelperMessage.token(credentialID: credentialID, provider: .openrouter, token: madeUpToken)
        var dumped = ""
        dump(message, to: &dumped)
        let children = Mirror(reflecting: message).children.map { String(reflecting: $0.value) }
        let rendered = [String(describing: message), String(reflecting: message), dumped, children.joined(separator: " ")]
        let everyFormIsSafe = rendered.allSatisfy {
            $0.contains(credentialID.uuidString) && $0.contains("token") && !$0.contains(madeUpToken)
        }
        #expect(everyFormIsSafe)
    }

    @Test("every token has the same eight-dot label")
    func fixedMask() {
        let inputs = ["", madeUpToken, "•• abc 🔒"]
        for input in inputs {
            let isFixed = MaskedLabel.forToken(input) == "••••••••"
            #expect(isFixed)
        }
    }

    @Test("version 1 cancel_request encodes request_id and refuses missing or malformed payloads")
    func cancelRequestRoundTrips() throws {
        let requestID = UUID(uuidString: "11223344-5566-7788-99AA-BBCCDDEEFF00")!
        let line = try LocalHelperMessage.cancelRequest(requestID: requestID).encodeLine()

        #expect(!line.contains(0x0A) && !line.contains(0x0D))
        let object = try #require((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])
        #expect(Set(object.keys) == ["version", "kind", "request_id"])
        #expect(object["version"] as? Int == 1)
        #expect(object["kind"] as? String == "cancel_request")
        guard case .cancelRequest(let decoded) = try LocalHelperMessage.decodeLine(line) else {
            Issue.record("cancel_request line returned wrong message kind")
            return
        }
        #expect(decoded == requestID)

        for refused in [
            #"{"version":1,"kind":"cancel_request"}"#,
            #"{"version":2,"kind":"cancel_request","request_id":"\#(requestID)"}"#,
            #"{"version":1,"kind":"cancel_request","request_id":"not-a-uuid"}"#,
            #"{"version":1,"kind":"cancel_request","request_id":"\#(requestID)","credential_id":"\#(credentialID)"}"#,
        ] {
            #expect(refuses(Data(refused.utf8)), "\(refused)")
        }

        let message = LocalHelperMessage.cancelRequest(requestID: requestID)
        let text = String(describing: message)
        #expect(text.contains("cancel_request") && text.contains(requestID.uuidString))
    }

    @Test("version 1 sign_in_code encodes credential_id and code, refuses invalid codes, and redacts the code")
    func signInCodeRoundTripsAndRedacts() throws {
        let authCode = "4/0AeanS0madeUpOAuthAuthorizationCodeForTestsOnly"
        let line = try LocalHelperMessage.signInCode(credentialID: credentialID, code: authCode).encodeLine()

        #expect(!line.contains(0x0A) && !line.contains(0x0D))
        let object = try #require((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])
        #expect(Set(object.keys) == ["version", "kind", "credential_id", "code"])
        #expect(object["version"] as? Int == 1)
        #expect(object["kind"] as? String == "sign_in_code")
        #expect(object["code"] as? String == authCode)
        guard case .signInCode(let id, let decoded) = try LocalHelperMessage.decodeLine(line) else {
            Issue.record("sign_in_code line returned wrong message kind")
            return
        }
        #expect(id == credentialID && decoded == authCode)

        let atLimit = String(repeating: "a", count: LocalHelperMessage.maxSignInCodeBytes)
        let overLimit = String(repeating: "a", count: LocalHelperMessage.maxSignInCodeBytes + 1)
        #expect(LocalHelperMessage.isValidSignInCode(atLimit))
        #expect(try !LocalHelperMessage.signInCode(credentialID: credentialID, code: atLimit).encodeLine().isEmpty)

        let invalidCodes = [
            "", "bad\ncode", "bad\rcode", "abc\r\ndef",
            "bad\u{0000}code", "bad\u{001B}code", "bad\u{007F}code",
            "bad\u{0085}code", "bad\u{2028}code", "bad\u{2029}code",
            overLimit,
        ]
        for bad in invalidCodes {
            #expect(!LocalHelperMessage.isValidSignInCode(bad), "\(bad.debugDescription)")
            #expect(throws: LocalHelperMessage.CodingError.invalidLine) {
                try LocalHelperMessage.signInCode(credentialID: credentialID, code: bad).encodeLine()
            }
        }
        let jsonInvalidCodes = [
            #"{"version":1,"kind":"sign_in_code","credential_id":"\#(credentialID)"}"#,
            #"{"version":1,"kind":"sign_in_code","credential_id":"\#(credentialID)","code":""}"#,
            #"{"version":1,"kind":"sign_in_code","credential_id":"\#(credentialID)","code":"a\nb"}"#,
            #"{"version":1,"kind":"sign_in_code","credential_id":"\#(credentialID)","code":"abc\r\ndef"}"#,
            #"{"version":1,"kind":"sign_in_code","credential_id":"\#(credentialID)","code":"a\u0000b"}"#,
            #"{"version":1,"kind":"sign_in_code","credential_id":"\#(credentialID)","code":"a\u001Bb"}"#,
            #"{"version":1,"kind":"sign_in_code","credential_id":"\#(credentialID)","code":"a\u2028b"}"#,
            #"{"version":1,"kind":"sign_in_code","credential_id":"\#(credentialID)","code":"\#(overLimit)"}"#,
            #"{"version":2,"kind":"sign_in_code","credential_id":"\#(credentialID)","code":"\#(authCode)"}"#,
            #"{"version":1,"kind":"sign_in_code","code":"\#(authCode)"}"#,
            #"{"version":1,"kind":"sign_in_code","credential_id":"\#(credentialID)","code":"\#(authCode)","provider":"gemini"}"#,
        ]
        for refused in jsonInvalidCodes {
            #expect(refuses(Data(refused.utf8)), "\(refused.prefix(120))")
        }

        let message = LocalHelperMessage.signInCode(credentialID: credentialID, code: authCode)
        var dumped = ""
        dump(message, to: &dumped)
        let children = Mirror(reflecting: message).children.map { String(reflecting: $0.value) }
        for rendered in [String(describing: message), String(reflecting: message), dumped, children.joined(separator: " ")] {
            #expect(rendered.contains(credentialID.uuidString) && rendered.contains("sign_in_code"))
            #expect(!rendered.contains(authCode))
        }
    }

    @Test("the credentials environment names are spelled as the helper expects")
    func environmentNames() {
        #expect(EnvironmentKeys.tokenStore == "LEVERAGE_TOKEN_STORE")
        #expect(EnvironmentKeys.providerAPIBase == "LEVERAGE_PROVIDER_API_BASE")
        #expect(EnvironmentKeys.readTimeoutSeconds == "LEVERAGE_READ_TIMEOUT_SECONDS")
    }
}
