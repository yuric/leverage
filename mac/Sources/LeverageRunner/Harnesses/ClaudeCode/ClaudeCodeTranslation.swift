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
        var arguments = [
            "-p", input.prompt, "--output-format", "json", "--no-session-persistence", "--permission-mode", mode,
            "--strict-mcp-config", "--setting-sources", "user",
        ]
        if input.purpose == .check { arguments += ["--tools", ""] }
        return arguments
            + HarnessTranslations.flags(model: ("--model", input.model), effort: ("--effort", input.effort))
    }

    func read(standardOutput: Data, outputFile: Data?) throws -> ToolAnswer {
        guard let result = HarnessTranslations.object(standardOutput) else { throw ToolFailure.unreadableOutput }
        if HarnessTranslations.flag(result["is_error"]) != false { throw ToolFailure.reportedError }
        guard let text = result["result"] as? String else { throw ToolFailure.unreadableOutput }
        return ToolAnswer(text: text, usage: HarnessTranslations.usage(result["usage"]))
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
}
