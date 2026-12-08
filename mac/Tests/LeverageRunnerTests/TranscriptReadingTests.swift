import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

/// Each harness's reading of its tool's output for a run's transcript
/// (FR-200), from the stand-ins' outputs and the recorded reply files: the
/// thread id, the agent's text, tool calls and results where the output
/// shows them, and nothing from output it cannot read.
@Suite("Transcript reading by harness")
struct TranscriptReadingTests {
    static func output(_ lines: [String: Any]...) throws -> Data {
        Data(try lines.map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), as: UTF8.self)
        }.joined(separator: "\n").utf8)
    }

    static func reply(_ provider: String, _ name: String) throws -> Data {
        try ReplyFile(provider, name).record.standardOutput
    }

    // MARK: Claude Code

    @Test("Claude Code: the result's session id and its answer")
    func claudeAnswer() throws {
        // The stand-in's success output.
        let output = try Self.output([
            "type": "result", "subtype": "success", "is_error": false, "result": "Done.\nLEVERAGE-EVIDENCE: a.txt",
            "session_id": "standin-session", "usage": ["input_tokens": 120, "output_tokens": 30],
        ])
        let transcript = ClaudeCodeTranslation().transcript(standardOutput: output, outputFile: nil)
        #expect(transcript.threadID == "standin-session")
        #expect(transcript.entries == [.init(.agent, "Done.\nLEVERAGE-EVIDENCE: a.txt")])
    }

    @Test("Claude Code: an error result is the tool's note, with the session id")
    func claudeError() throws {
        let transcript = ClaudeCodeTranslation().transcript(
            standardOutput: try Self.reply("claude", "run-signed-out.json"), outputFile: nil)
        #expect(transcript.threadID == "LVRG-REPLY-9e94c48f573f")
        #expect(transcript.entries == [.init(.note, "The tool reported an error: Not logged in · Please run /login")])
        let answer = ClaudeCodeTranslation().transcript(
            standardOutput: try Self.reply("claude", "run-answer-names-a-limit.json"), outputFile: nil)
        #expect(answer.entries.map(\.kind) == [.agent])
    }

    @Test("Claude Code, Agy and opencode: output that is no JSON gives nothing")
    func unreadable() {
        let garbage = Data("not json at all\n".utf8)
        #expect(ClaudeCodeTranslation().transcript(standardOutput: garbage, outputFile: nil) == .unreadable)
        #expect(AgyTranslation().transcript(standardOutput: garbage, outputFile: nil) == .unreadable)
        #expect(OpenCodeTranslation(provider: .openaiApi).transcript(standardOutput: garbage, outputFile: nil)
            == .unreadable)
        #expect(CodexTranslation().transcript(standardOutput: garbage, outputFile: nil) == .unreadable)
        #expect(GrokTranslation().transcript(standardOutput: Data([0xFF, 0xFE]), outputFile: nil) == .unreadable)
        #expect(GrokTranslation().transcript(standardOutput: Data(" \n".utf8), outputFile: nil) == .unreadable)
    }

    // MARK: Codex

    @Test("Codex: the thread id, the agent's message, commands with their output, file changes and tool calls")
    func codexItems() throws {
        let output = try Self.output(
            ["type": "thread.started", "thread_id": "standin-thread"],
            ["type": "turn.started"],
            ["type": "item.completed", "item": [
                "type": "command_execution", "command": "ls -la", "aggregated_output": "README.md\n", "exit_code": 0,
            ]],
            ["type": "item.completed", "item": ["type": "reasoning", "text": "Thinking."]],
            ["type": "item.completed", "item": [
                "type": "file_change", "changes": [["path": "index.html", "kind": "update"]],
            ]],
            ["type": "item.completed", "item": [
                "type": "mcp_tool_call", "server": "docs", "tool": "search", "arguments": ["q": "prices"],
                "result": "two hits",
            ]],
            ["type": "item.completed", "item": ["type": "web_search", "query": "price list"]],
            ["type": "item.completed", "item": ["type": "agent_message", "text": "LEVERAGE-EVIDENCE: index.html"]],
            ["type": "turn.completed", "usage": ["input_tokens": 200, "output_tokens": 40]])
        let transcript = CodexTranslation().transcript(standardOutput: output, outputFile: Data("ignored".utf8))
        #expect(transcript.threadID == "standin-thread")
        #expect(transcript.entries == [
            .init(.toolCall, "Command: ls -la"),
            .init(.toolResult, "README.md\n\nExit code: 0"),
            .init(.toolCall, "File change: update index.html"),
            .init(.toolCall, #"Tool docs.search: {"q":"prices"}"#),
            .init(.toolResult, "two hits"),
            .init(.toolCall, "Web search: price list"),
            .init(.agent, "LEVERAGE-EVIDENCE: index.html"),
        ])
    }

    @Test("Codex: a failed run keeps its agent message and its failure, not each reconnect line")
    func codexFailure() throws {
        let failed = CodexTranslation().transcript(
            standardOutput: try Self.reply("codex", "run-failed.json"), outputFile: nil)
        #expect(failed.threadID == "LVRG-REPLY-fd2389b37da5")
        #expect(failed.entries == [
            .init(.agent, "The 5-hour limit test returns 401 Unauthorized."),
            .init(.note, "The tool reported an error: stream disconnected before completion"),
        ])
        let signedOut = CodexTranslation().transcript(
            standardOutput: try Self.reply("codex", "run-signed-out.json"), outputFile: nil)
        #expect(signedOut.threadID == "LVRG-REPLY-6a2cc8f4a241")
        #expect(signedOut.entries.map(\.kind) == [.note, .note], "the error item and the failed turn only")
        #expect(!signedOut.entries.contains { $0.text.contains("Reconnecting") })
    }

    @Test("Codex: with no agent message, the answer file is the agent's text")
    func codexAnswerFile() throws {
        let output = try Self.output(["type": "thread.started", "thread_id": "t"], ["type": "turn.completed"])
        let transcript = CodexTranslation().transcript(standardOutput: output, outputFile: Data("ready".utf8))
        #expect(transcript.entries == [.init(.agent, "ready")])
    }

    // MARK: Antigravity

    @Test("Antigravity: the conversation id and the response; a failure's error is a note")
    func agy() throws {
        let output = try Self.output([
            "conversation_id": "standin-conversation", "status": "SUCCESS", "response": "ready\n", "num_turns": 1,
        ])
        let transcript = AgyTranslation().transcript(standardOutput: output, outputFile: nil)
        #expect(transcript.threadID == "standin-conversation")
        #expect(transcript.entries == [.init(.agent, "ready\n")])
        let failed = AgyTranslation().transcript(
            standardOutput: try Self.reply("gemini", "run-failed.json"), outputFile: nil)
        #expect(failed.threadID == "LVRG-REPLY-6c0dba2fccec")
        #expect(failed.entries == [.init(.note, "The tool reported an error: Internal error while running the agent.")])
    }

    // MARK: Grok

    @Test("Grok: its JSON answer's text is one agent entry, and its session id the thread id")
    func grok() throws {
        let transcript = GrokTranslation().transcript(standardOutput: try Self.reply("grok", "run-failed.json"),
                                                      outputFile: nil)
        #expect(transcript.threadID == "LVRG-REPLY-332b4d1d287a")
        #expect(transcript.entries == [.init(.agent,
            "I checked the weekly limit settings; the API says you are not authenticated there.\n")])
    }

    // MARK: opencode

    @Test("opencode: the session id, tool calls with their input and output, and the text")
    func opencode() throws {
        // The spike's sample lines (section 2).
        let output = try Self.output(
            ["type": "step_start", "sessionID": "ses_1", "part": ["type": "step-start"]],
            ["type": "tool_use", "sessionID": "ses_1", "part": [
                "type": "tool", "id": "call_1", "tool": "read",
                "state": ["status": "completed", "input": ["path": "README.md"], "output": "# Readme"],
            ]],
            ["type": "tool_use", "sessionID": "ses_1", "part": [
                "type": "tool", "tool": "bash", "state": ["status": "error", "input": ["command": "make"],
                                                          "error": "denied"],
            ]],
            ["type": "step_finish", "sessionID": "ses_1", "part": ["reason": "tool-calls"]],
            ["type": "text", "sessionID": "ses_1", "part": ["type": "text", "text": "The answer."]],
            ["type": "step_finish", "sessionID": "ses_1", "part": ["reason": "stop"]])
        let transcript = OpenCodeTranslation(provider: .openaiApi).transcript(standardOutput: output, outputFile: nil)
        #expect(transcript.threadID == "ses_1")
        #expect(transcript.entries == [
            .init(.toolCall, #"Tool read: {"path":"README.md"}"#),
            .init(.toolResult, "# Readme"),
            .init(.toolCall, #"Tool bash: {"command":"make"}"#),
            .init(.toolResult, "denied"),
            .init(.agent, "The answer."),
        ])
    }

    @Test("a tool call's object input keeps its slashes as they are, so the transcript's redaction sees them")
    func objectInputSlashes() throws {
        let output = try Self.output(
            ["type": "tool_use", "sessionID": "ses_1", "part": [
                "type": "tool", "tool": "bash",
                "state": ["status": "completed", "input": ["command": "psql postgres://app@db/x"], "output": "ok"],
            ]])
        let transcript = OpenCodeTranslation(provider: .openaiApi).transcript(standardOutput: output, outputFile: nil)
        #expect(transcript.entries.first == .init(.toolCall, #"Tool bash: {"command":"psql postgres://app@db/x"}"#))
        #expect(HarnessTranslations.text(["path": "a/b"]) == #"{"path":"a/b"}"#)
    }

    @Test("opencode: an error line is a note with its type and status, never the provider's reply body")
    func opencodeError() throws {
        let output = try ReplyFile("opencode/openai_api", "run-signed-out.json").record.standardOutput
        let transcript = OpenCodeTranslation(provider: .openaiApi).transcript(standardOutput: output, outputFile: nil)
        #expect(transcript.threadID == "LVRG-REPLY-c5def3100323")
        #expect(transcript.entries == [.init(
            .note, "The tool reported an error: provider.auth, status 401, Provider request failed with HTTP 401")])
        #expect(!transcript.entries.contains { $0.text.contains("incorrect key") })
    }

    // MARK: Read access

    @Test("Claude Code: a build with earlier transcripts adds --add-dir for their folder, and nothing else does")
    func claudeAddDir() {
        let translation = ClaudeCodeTranslation()
        func input(_ purpose: ToolPurpose, _ folders: [String]) -> TranslationInput {
            TranslationInput(
                prompt: "p", folder: "/work", purpose: purpose, model: nil, effort: nil, outputFile: nil,
                timeoutSeconds: 60, readableFolders: folders)
        }
        let build = translation.arguments(input(.build, ["/tmp/leverage-transcripts-x"]))
        let index = build.firstIndex(of: "--add-dir")
        #expect(index.map { build[$0 + 1] } == "/tmp/leverage-transcripts-x")
        #expect(!translation.arguments(input(.build, [])).contains("--add-dir"))
        #expect(!translation.arguments(input(.review, ["/tmp/x"])).contains("--add-dir"))
        #expect(!translation.isolatedArguments(input(.build, ["/tmp/x"])).contains("--add-dir"))
    }
}
