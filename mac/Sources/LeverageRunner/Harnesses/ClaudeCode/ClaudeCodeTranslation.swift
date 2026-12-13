import Foundation
import LeverageKit

/// Claude Code, the harness `claude_code` (PV-2): its command line, the
/// reading of its output, and its limit and sign-out rules (FR-068). It is
/// the reference the other translations follow (CL-2).
///
/// `claude -p <prompt> --output-format json --no-session-persistence
/// --permission-mode <mode> --strict-mcp-config --setting-sources user`.
/// The check adds `--tools ""` (probe); a review runs `dontAsk` and a build
/// `acceptEdits` (help), each with `--model` and `--effort` when set (help).
/// A build with earlier runs' transcripts adds `--add-dir <folder>` (help),
/// so that it may read them (FR-201).
/// `--strict-mcp-config` takes no value and `--setting-sources user` is a
/// value its help lists (WP11's step 0): with `CLAUDE_CONFIG_DIR` on the
/// account folder Leverage made, the work folder's own settings, hooks and
/// MCP servers are not loaded (CL-8). Never `--bare` (it ignores the login)
/// and never a mode or flag that skips permissions.
///
/// The answer is `result`; the run failed when the exit is not 0 or
/// `is_error` is true; tokens are `usage.input_tokens` plus
/// `usage.output_tokens` (probe).
///
/// Detection (plan HD-7, HD-8): one result object whose `result` is the
/// agent's answer, or, when `is_error` is true, the tool's own error text.
/// Only that error text is read, so an answer that talks of a limit or of
/// being logged out is never taken for one. The sign-out wording was
/// recorded from Claude Code 2.1.325 with no login; every limit and rate
/// limit reply is invented, because none has been seen.
///
/// A mention reply or a recommendation (FR-131) runs the check's arguments,
/// `--permission-mode dontAsk` and `--tools ""`, with `--model` and
/// `--effort`: best-effort isolation, which the owner accepted on
/// 2026-12-03. Hooks and plugins in the account folder's user settings, and
/// managed settings, still load; that nothing else is reachable is not
/// verified.
struct ClaudeCodeTranslation: IsolatedHarnessTranslation {
    var usesOutputFile: Bool { false }

    func isolatedArguments(_ input: TranslationInput) -> [String] {
        arguments(input.with(purpose: .check))
    }

    func arguments(_ input: TranslationInput) -> [String] {
        let mode = input.purpose == .build ? "acceptEdits" : "dontAsk"
        let checks = input.purpose == .build ? ProjectChecks.validated(input.buildCommands) : []
        var arguments = [
            "-p", input.prompt, "--output-format", checks.isEmpty ? "json" : "stream-json", "--no-session-persistence", "--permission-mode", mode,
            "--strict-mcp-config",
        ]
        if input.purpose == .inspect {
            // Only inspect local evidence before Start action (FR-212).
            // Older versions without restricted mode must fail closed.
            arguments += ["--restricted", "--disable-slash-commands", "--tools", "Read,Glob,Grep"]
        } else {
            arguments += ["--setting-sources", "user"]
            if input.purpose == .check { arguments += ["--tools", ""] }
        }
        if !checks.isEmpty {
            // FR-217. No sandbox fallback and no automatic approval of arbitrary shell commands.
            let settings = #"{"sandbox":{"enabled":true,"failIfUnavailable":true,"network":{"allowedDomains":[]},"allowUnsandboxedCommands":false,"autoAllowBashIfSandboxed":false,"excludedCommands":[]}}"#
            arguments += ["--verbose", "--settings", settings]
            // --add-dir would also grant writes. Restrict the rule grammar to literal paths.
            for folder in input.readableFolders {
                let path = URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
                if path.range(of: #"\A/(?:[A-Za-z0-9_ .-]+/)*[A-Za-z0-9_ .-]+\z"#,
                              options: .regularExpression) != nil {
                    arguments += ["--allowedTools", "Read(/\(path)/**)"]
                }
            }
            for command in checks { arguments += ["--allowedTools", "Bash(\(command):*)"] }
        }
        // Earlier runs' transcripts, in a folder outside the work folder,
        // which a build may read (FR-201); `--add-dir` gives the tool that
        // folder besides its own (help).
        if input.purpose == .build && checks.isEmpty {
            for folder in input.readableFolders { arguments += ["--add-dir", folder] }
        }
        return arguments
            + HarnessTranslations.flags(model: ("--model", input.model), effort: ("--effort", input.effort))
    }

    func read(standardOutput: Data, outputFile: Data?) throws -> ToolAnswer {
        let objects = ReplyReading.jsonObjects(in: String(decoding: standardOutput, as: UTF8.self))
        guard let result = objects.last, objects.count == 1 || result["type"] as? String == "result" else {
            throw ToolFailure.unreadableOutput
        }
        if HarnessTranslations.flag(result["is_error"]) != false { throw ToolFailure.reportedError }
        guard let text = result["result"] as? String else { throw ToolFailure.unreadableOutput }
        return ToolAnswer(text: text, usage: HarnessTranslations.usage(result["usage"]))
    }

    /// The transcript of a run (FR-200): `--output-format json` prints one
    /// result object, whose `session_id` is the thread id and whose `result`
    /// is the agent's final answer, or, with `is_error`, the tool's own
    /// error text, kept as a note. Project checks use stream-json so the
    /// matching Bash requests and results are also observable.
    func transcript(standardOutput: Data, outputFile: Data?) -> HarnessTranscript {
        let objects = ReplyReading.jsonObjects(in: String(decoding: standardOutput, as: UTF8.self))
        guard let result = objects.last(where: { $0["type"] as? String == "result" }) ?? objects.last else {
            return .unreadable
        }
        var transcript = HarnessTranscript(threadID: HarnessTranslations.string(result["session_id"]))
        var pending: [String: String] = [:]
        for object in objects {
            guard let message = object["message"] as? [String: Any],
                  let blocks = message["content"] as? [[String: Any]] else { continue }
            for block in blocks {
                if object["type"] as? String == "assistant", block["type"] as? String == "tool_use",
                   block["name"] as? String == "Bash", let id = block["id"] as? String,
                   let input = block["input"] as? [String: Any], let line = input["command"] as? String {
                    pending[id] = line
                    transcript.entries.append(.init(.toolCall, "Command: \(line)"))
                } else if object["type"] as? String == "user", block["type"] as? String == "tool_result",
                          let id = block["tool_use_id"] as? String, let line = pending.removeValue(forKey: id) {
                    let result = object["tool_use_result"] as? [String: Any]
                    let code = result?["exitCode"] as? Int
                    if result != nil || (block["content"] as? String)?.hasPrefix("Exit code ") == true {
                        transcript.commands.append(.init(line: line, exitStatus: code))
                    }
                    transcript.entries.append(.init(.toolResult, (block["content"] as? String) ?? "Result not shown"))
                }
            }
        }
        if let text = HarnessTranslations.string(result["result"]) {
            transcript.entries.append(HarnessTranslations.flag(result["is_error"]) == true
                ? .init(.note, "The tool reported an error: \(text)") : .init(.agent, text))
        }
        return transcript
    }

    // MARK: Limit and sign-out

    var testedToolVersions: [String] { ["2.1.325"] }
    var rules: [DetectorRule] {
        [
            DetectorRule(
                name: "an error result saying it is not logged in is a sign-out",
                replyFile: "run-signed-out.json", basis: .recordedNoLogin),
            DetectorRule(
                name: "an error result naming a window's limit is a limit, with the time it states",
                replyFile: "run-limit-five-hour.json", basis: .invented),
            DetectorRule(
                name: "five-hour limit with no reset time",
                replyFile: "run-limit-five-hour-no-reset.json", basis: .invented),
            DetectorRule(
                name: "a limit that states no time has no reset time",
                replyFile: "run-limit-weekly-no-reset.json", basis: .invented),
            DetectorRule(
                name: "an error result with a 429 or a rate limit and no window is a short rate limit",
                replyFile: "run-rate-limited.json", basis: .invented),
            DetectorRule(
                name: "any other error result is a failure",
                replyFile: "run-failed.json", basis: .invented),
            DetectorRule(
                name: "a result that is no error is never read, whatever the answer says",
                replyFile: "run-answer-names-a-limit.json", basis: .invented),
        ]
    }

    static let signedOutPhrases = ["not logged in", "please run /login"]

    func outcome(of evidence: RunEvidence, at now: Date) -> RunOutcome {
        guard case .process(let run) = evidence, run.endedByItself else { return .failed }
        let result = ReplyReading.jsonObjects(in: run.outputText).last { $0["type"] as? String == "result" }
        let errorText: String
        if let result {
            if result["is_error"] as? Bool == true {
                errorText = result["result"] as? String ?? ""
            } else if run.exitedZero {
                return .failed
            } else {
                errorText = run.errorText
            }
        } else {
            guard !run.exitedZero else { return .failed }
            errorText = run.outputText + "\n" + run.errorText
        }
        return ReplyReading.outcome(errorText: errorText, signedOutPhrases: Self.signedOutPhrases)
    }

    func failureDetail(_ run: ToolRunRecord) -> String? {
        let objects = ReplyReading.jsonObjects(in: run.outputText)
        if let result = objects.last(where: { $0["type"] as? String == "result" }),
           HarnessTranslations.flag(result["is_error"]) == true,
           let message = HarnessTranslations.trimmedNonEmpty(result["result"]) {
            return message
        }
        return HarnessTranslations.defaultFailureDetail(run)
    }
}
