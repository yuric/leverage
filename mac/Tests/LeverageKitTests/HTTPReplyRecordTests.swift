import Foundation
import Testing

@testable import LeverageKit

/// FR-067: a failed provider request is judged from a bounded record only:
/// the status, the provider's allowed response headers, and the error
/// fields, each at most 64 bytes. No token and no other byte of the body
/// reaches it, and printing it shows sizes and the status only.
@Suite("HTTP reply record")
struct HTTPReplyRecordTests {
    private static let token = "pretend-LVRG-TOKEN-a1b2c3d4e5f6-unit-test"
    private static let secret = "standin.owner@example.invalid"

    private func reply(_ status: Int, headers: [String: String] = [:], body: String) -> ProviderHTTP.Response {
        ProviderHTTP.Response(status: status, headers: headers, body: Data(body.utf8))
    }

    @Test("the record keeps the status and the wire family's two error fields")
    func errorFields() {
        let record = HTTPReplyRecord(reply(429, body: #"""
            {"error": {"code": "rate_limit_exceeded", "type": "requests", "message": "\#(Self.secret)"}}
            """#), provider: .openaiApi)
        #expect(record.status == 429)
        #expect(record.errorCode == "rate_limit_exceeded")
        #expect(record.errorType == "requests")
    }

    @Test("a whole-number code is kept as its decimal text; any other value is no field")
    func numericCode() {
        let numeric = HTTPReplyRecord(reply(402, body: #"{"error": {"code": 402}}"#), provider: .openrouter)
        #expect(numeric.errorCode == "402")
        for value in ["1.5", "true", "null", #"{"a": 1}"#, #"["a"]"#, "1e30"] {
            let other = HTTPReplyRecord(
                reply(400, body: #"{"error": {"code": \#(value), "type": \#(value)}}"#), provider: .openrouter)
            #expect(other.errorCode == nil, "\(value)")
            #expect(other.errorType == nil, "\(value)")
        }
    }

    @Test("a field over 64 bytes is not kept, and one of exactly 64 bytes is")
    func fieldBound() {
        let atLimit = String(repeating: "a", count: 64)
        let overLimit = String(repeating: "a", count: 65)
        let wide = String(repeating: "é", count: 33) // 66 bytes, 33 characters
        let record = HTTPReplyRecord(reply(
            400, headers: ["anthropic-ratelimit-requests-remaining": overLimit],
            body: #"{"error": {"code": "\#(atLimit)", "type": "\#(wide)"}}"#), provider: .claudeApi)
        #expect(record.errorCode == atLimit)
        #expect(record.errorType == nil)
        #expect(record.headers.isEmpty)
        #expect(HTTPReplyRecord.fieldByteLimit == 64)
    }

    @Test("only the provider's allowed response headers are kept, under their lowercase names")
    func allowedHeaders() {
        let headers = [
            "Anthropic-RateLimit-Requests-Remaining": "4",
            "Set-Cookie": "test=\(Self.secret)",
            "X-Extra": Self.token,
            "Retry-After": "30",
        ]
        let claude = HTTPReplyRecord(reply(429, headers: headers, body: "{}"), provider: .claudeApi)
        #expect(claude.headers == ["anthropic-ratelimit-requests-remaining": "4"])
        let openrouter = HTTPReplyRecord(reply(429, headers: headers, body: "{}"), provider: .openrouter)
        #expect(openrouter.headers.isEmpty)
        let direct = HTTPReplyRecord(
            status: 429, headers: headers, allowedHeaders: ["retry-after"], errorCode: nil, errorType: nil)
        #expect(direct.headers == ["retry-after": "30"])
    }

    @Test("a body that is not the error shape gives no field, and the record holds no other body byte")
    func noOtherBody() {
        let bodies = [
            "not json \(Self.secret)", #"{"message": "\#(Self.secret)"}"#, #"["\#(Self.secret)"]"#,
            #"{"error": "\#(Self.secret)"}"#, #"{"error": {"message": "\#(Self.secret)", "param": "\#(Self.token)"}}"#,
        ]
        for body in bodies {
            let record = HTTPReplyRecord(reply(500, body: body), provider: .openaiApi)
            #expect(record.errorCode == nil && record.errorType == nil, "\(body)")
            #expect(record == HTTPReplyRecord(
                status: 500, headers: [:], allowedHeaders: [], errorCode: nil, errorType: nil))
        }
        // Its equality compares every stored property, so a record made from
        // a body full of other text equals one made from the two fields
        // alone: nothing else of the body is held.
        let full = HTTPReplyRecord(reply(400, headers: ["X-Extra": Self.token], body: #"""
            {"error": {"code": "c", "type": "t", "message": "\#(Self.secret)", "param": "\#(Self.token)"},
             "detail": "\#(Self.secret)"}
            """#), provider: .openaiApi)
        #expect(full == HTTPReplyRecord(status: 400, headers: [:], allowedHeaders: [], errorCode: "c", errorType: "t"))
    }

    @Test("printing, dumping or interpolating a record shows the status and sizes, never a value")
    func printsSizesOnly() {
        let record = HTTPReplyRecord(
            status: 401, headers: ["retry-after": Self.secret], allowedHeaders: ["retry-after"],
            errorCode: "invalid_api_key", errorType: Self.secret)
        var dumped = ""
        dump(record, to: &dumped)
        let evidence = RunEvidence.http(record)
        var dumpedEvidence = ""
        dump(evidence, to: &dumpedEvidence)
        for text in [
            String(describing: record), String(reflecting: record), "\(record)", dumped,
            String(describing: evidence), String(reflecting: evidence), dumpedEvidence,
        ] {
            #expect(!text.contains("standin.owner"), "\(text)")
            #expect(!text.contains("invalid_api_key"), "\(text)")
            #expect(text.contains("401"), "\(text)")
        }
        #expect(String(describing: record).contains("15 bytes"))
    }

    @Test("run evidence is a tool run's record or an HTTP reply record, and prints as either does")
    func evidence() {
        let tool = ToolRunRecord(
            termination: .exited(1), standardOutput: Data(Self.secret.utf8), standardError: Data())
        let process = RunEvidence.process(tool)
        #expect(String(describing: process) == String(describing: tool))
        var dumped = ""
        dump(process, to: &dumped)
        #expect(!dumped.contains("standin.owner"))
        #expect(process != .http(HTTPReplyRecord(
            status: 500, headers: [:], allowedHeaders: [], errorCode: nil, errorType: nil)))
    }
}
