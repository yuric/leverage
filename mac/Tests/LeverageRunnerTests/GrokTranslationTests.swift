import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

/// Grok Build's translation: `--output-format json`, whose one object
/// carries the answer and the run's token usage (xAI's headless guide,
/// grok-build 2bdd1d6, "### json"), its broad limit and sign-out words, and
/// the note an unrecognised failure leaves.
@Suite("Grok Build's translation")
struct GrokTranslationTests {
    static func input(_ purpose: ToolPurpose, model: String? = nil) -> TranslationInput {
        TranslationInput(
            prompt: "Do it.", folder: "/work", purpose: purpose, model: model, effort: "high", outputFile: nil,
            timeoutSeconds: 120)
    }

    static func failed(exit: Int32, stdout: String = "", stderr: String) -> RunEvidence {
        .process(ToolRunRecord(
            termination: .exited(exit), standardOutput: Data(stdout.utf8), standardError: Data(stderr.utf8)))
    }

    @Test("every purpose asks for the JSON output, and the isolated reply too")
    func jsonOutput() {
        let grok = GrokTranslation()
        #expect(grok.arguments(Self.input(.check)) == ["-p", "Do it.", "--cwd", "/work", "--output-format", "json"])
        #expect(grok.arguments(Self.input(.review, model: "grok-4.7")) == [
            "-p", "Do it.", "--cwd", "/work", "--output-format", "json", "--permission-mode", "plan",
            "-m", "grok-4.7",
        ])
        #expect(grok.arguments(Self.input(.build, model: "grok-4.7")) == [
            "-p", "Do it.", "--cwd", "/work", "--output-format", "json", "--permission-mode", "acceptEdits",
            "-m", "grok-4.7",
        ])
        #expect(grok.isolatedArguments(Self.input(.build)).contains("--output-format"))
    }

    @Test("an answer's text and its usage: uncached input, output and both cache buckets, no cost")
    func readsUsage() throws {
        let output = #"""
            {"text":"ready","stopReason":"end_turn","sessionId":"made-up-session","num_turns":2,
             "usage":{"input_tokens":7210,"cache_read_input_tokens":41000,"cache_creation_input_tokens":12,
                      "output_tokens":1893,"reasoning_tokens":412,"total_tokens":50115},
             "total_cost_usd":0.01268905}
            """#
        let answer = try GrokTranslation().read(standardOutput: Data(output.utf8), outputFile: nil)
        #expect(answer.text == "ready")
        #expect(answer.usage == RunUsage(
            inputTokens: 7210, outputTokens: 1893, cacheReadTokens: 41000, cacheWriteTokens: 12))
        #expect(answer.usage.tokens == 9103)
    }

    @Test("an answer without usage reports zero tokens, as every harness whose output gives none does (RunUsage.none)")
    func noUsage() throws {
        let incomplete = #"{"text":"ready","stopReason":"end_turn","usage_is_incomplete":true}"#
        #expect(try GrokTranslation().read(standardOutput: Data(incomplete.utf8), outputFile: nil).usage == .none)
    }

    @Test("an error object, the signed-out text or plain text is no answer")
    func notAnAnswer() {
        let grok = GrokTranslation()
        #expect(throws: ToolFailure.reportedError) {
            try grok.read(standardOutput: Data(#"{"type":"error","message":"Couldn't start session"}"#.utf8),
                          outputFile: nil)
        }
        #expect(throws: ToolFailure.reportedError) {
            try grok.read(standardOutput: Data("You are not authenticated.\n".utf8), outputFile: nil)
        }
        #expect(throws: ToolFailure.unreadableOutput) {
            try grok.read(standardOutput: Data("ready\n".utf8), outputFile: nil)
        }
        #expect(throws: ToolFailure.unreadableOutput) {
            try grok.read(standardOutput: Data(#"{"stopReason":"end_turn"}"#.utf8), outputFile: nil)
        }
    }

    @Test("the transcript: the session id, the answer, and an error object as a note")
    func transcript() {
        let grok = GrokTranslation()
        let answered = grok.transcript(
            standardOutput: Data(#"{"text":"ready","sessionId":"made-up-session"}"#.utf8), outputFile: nil)
        #expect(answered == HarnessTranscript(threadID: "made-up-session", entries: [.init(.agent, "ready")]))
        let error = grok.transcript(
            standardOutput: Data(#"{"type":"error","message":"Couldn't start session"}"#.utf8), outputFile: nil)
        #expect(error.entries == [.init(.note, "The tool reported an error: Couldn't start session")])
    }

    @Test("Grok's own signed-out words are a sign-out, at the start of a line of standard error or of the tool's final error message",
          arguments: [
              "You are not authenticated.",
              "  you are NOT authenticated",
              "You are not authenticated. Run grok login",
              "You are not authenticated: run grok login",
              "You are not authenticated!",
          ])
    func signedOut(_ text: String) {
        let grok = GrokTranslation()
        #expect(grok.outcome(of: Self.failed(exit: 1, stderr: text), at: Date()) == .signedOut)
        #expect(grok.outcome(of: Self.failed(exit: 1, stderr: "Starting session\n\(text)\nbye"), at: Date())
            == .signedOut)
        let object = #"{"type":"error","message":"\#(text)"}"#
        #expect(grok.outcome(of: Self.failed(exit: 1, stdout: object, stderr: ""), at: Date()) == .signedOut)
    }

    @Test("another program's \"You are not authenticated\" inside a longer line or without a terminating boundary is a plain failure, left to the sign-in probe",
          arguments: [
              "gh: You are not authenticated",
              "Error: You are not authenticated.",
              "MCP server github failed: You are not authenticated with this server",
              "You are not authenticated with GitHub",
              "You are not authenticated to access this repository.",
              "You are not authenticated, check your MCP token",
          ])
    func signedOutWordsElsewhereFail(_ text: String) {
        let grok = GrokTranslation()
        #expect(grok.outcome(of: Self.failed(exit: 1, stderr: text), at: Date()) == .failed, "\(text)")
        let object = #"{"type":"error","message":"\#(text)"}"#
        #expect(grok.outcome(of: Self.failed(exit: 1, stdout: object, stderr: ""), at: Date()) == .failed, "\(text)")
        let mcpError = #"{"type":"error","message":"tool call failed","error":{"message":"You are not authenticated"}}"#
        #expect(grok.outcome(of: Self.failed(exit: 1, stdout: mcpError, stderr: ""), at: Date()) == .failed,
                "only the error object's own message is read")
    }

    @Test("only the final JSON object on stdout is read for error messages; earlier JSON error objects never trigger signedOut or limit")
    func earlierErrorObjectsIgnored() {
        let grok = GrokTranslation()
        let earlierAuthThenOtherError = """
            {"type":"error","message":"You are not authenticated."}
            {"type":"error","message":"tool failed"}
            """
        #expect(grok.outcome(of: Self.failed(exit: 1, stdout: earlierAuthThenOtherError, stderr: ""), at: Date()) == .failed)

        let earlierAuthThenAnswer = """
            {"type":"error","message":"You are not authenticated."}
            {"text":"partial answer"}
            """
        #expect(grok.outcome(of: Self.failed(exit: 1, stdout: earlierAuthThenAnswer, stderr: ""), at: Date()) == .failed)

        let earlierLimitThenOtherError = """
            {"type":"error","message":"You have reached your weekly usage limit."}
            {"type":"error","message":"connection reset"}
            """
        #expect(grok.outcome(of: Self.failed(exit: 1, stdout: earlierLimitThenOtherError, stderr: ""), at: Date()) == .failed)

        let earlierNoticeThenFinalAuth = """
            {"type":"info","message":"starting"}
            {"type":"error","message":"You are not authenticated."}
            """
        #expect(grok.outcome(of: Self.failed(exit: 1, stdout: earlierNoticeThenFinalAuth, stderr: ""), at: Date()) == .signedOut)
    }

    @Test("other auth words are a plain failure, left to the sign-in probe, so a stray 401 stops no Grok work",
          arguments: [
              "MCP server github: 401 Unauthorized",
              "error: not logged in to the MCP server; run `grok login`",
              "Please log in again: your session expired",
              "Authentication required by the proxy",
              "token expired for tool fetch",
          ])
    func otherAuthWordsFail(_ text: String) {
        let grok = GrokTranslation()
        #expect(grok.outcome(of: Self.failed(exit: 1, stderr: text), at: Date()) == .failed, "\(text)")
        let object = #"{"type":"error","message":"\#(text.replacingOccurrences(of: "`", with: ""))"}"#
        #expect(grok.outcome(of: Self.failed(exit: 1, stdout: object, stderr: ""), at: Date()) == .failed)
    }

    @Test("the answer is the last JSON object, after any line of text before it")
    func lastObject() throws {
        let output = "A new version of grok is available.\n"
            + #"{"text":"ready","sessionId":"made-up","usage":{"input_tokens":5,"output_tokens":2}}"# + "\n"
        let answer = try GrokTranslation().read(standardOutput: Data(output.utf8), outputFile: nil)
        #expect(answer.text == "ready")
        #expect(answer.usage == RunUsage(inputTokens: 5, outputTokens: 2))
    }

    @Test("limit and rate-limit words are matched broadly", arguments: [
        ("You have reached your weekly usage limit.", RunOutcome.limit(window: .weekly, resetAt: nil)),
        ("Usage limit: the 5-hour window is used up", RunOutcome.limit(window: .fiveHour, resetAt: nil)),
        ("Spend limit reached for this team", RunOutcome.limit(window: .spend, resetAt: nil)),
        ("429 Too Many Requests", RunOutcome.rateLimited),
        ("Rate limited, slow down", RunOutcome.rateLimited),
        ("RESOURCE_EXHAUSTED: quota", RunOutcome.rateLimited),
    ])
    func limits(_ text: String, _ expected: RunOutcome) {
        #expect(GrokTranslation().outcome(of: Self.failed(exit: 1, stderr: text), at: Date()) == expected)
    }

    /// The shared reading takes "limit" beside a window's words anywhere on
    /// standard error, so another program's words can read as a limit. A
    /// limit holds the login until its reset; it stops no work for good.
    /// Kept as it is, and shown here, until Grok's real limit words are seen.
    @Test("the broad limit match also reads another program's words beside a window as a limit")
    func broadLimitMatch() {
        let text = "weekly digest job hit its retry limit"
        #expect(GrokTranslation().outcome(of: Self.failed(exit: 1, stderr: text), at: Date())
            == .limit(window: .weekly, resetAt: nil))
    }

    @Test("the agent's own answer never reads as a sign-out, even in a JSON answer")
    func answerIsNeverRead() {
        let answer = #"{"text":"You are not authenticated. Weekly limit reached."}"#
        #expect(GrokTranslation().outcome(of: Self.failed(exit: 1, stdout: answer, stderr: ""), at: Date()) == .failed)
    }

    @Test("an unrecognised failure is a plain failure, noted as Grok stopped with its exit code")
    func unrecognised() {
        let grok = GrokTranslation()
        let run = ToolRunRecord(
            termination: .exited(3), standardOutput: Data(), standardError: Data("panicked at src/main.rs".utf8))
        #expect(grok.outcome(of: .process(run), at: Date()) == .failed)
        #expect(grok.stoppedNote(run) == "Grok stopped: 3")
        let signedOut = ToolRunRecord(
            termination: .exited(1), standardOutput: Data(), standardError: Data("You are not authenticated.".utf8))
        #expect(grok.stoppedNote(signedOut) == nil)
        let answered = ToolRunRecord(termination: .exited(0), standardOutput: Data(), standardError: Data())
        #expect(grok.stoppedNote(answered) == nil)
        #expect(ClaudeCodeTranslation().stoppedNote(run) == nil)
    }
}
