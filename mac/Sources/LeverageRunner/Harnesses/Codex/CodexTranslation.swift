import Foundation
import LeverageKit

/// Codex, the harness `codex` (PV-2): its command line, the reading of its
/// output, and its limit and sign-out rules (FR-068).
///
/// `codex exec <prompt> --json --sandbox <mode> --skip-git-repo-check
/// --ephemeral -C <folder> -o <file>` (probe). A review and the check run
/// `read-only`, a build `workspace-write` (help); `-m` when set (help).
/// Effort is not passed: it is a configuration key, not a flag, and which
/// key is not verified.
///
/// The answer is the `-o` file; the run failed when the exit is not 0 or
/// a JSON line has `type: turn.failed`; tokens are `turn.completed`'s
/// `usage.input_tokens` plus `usage.output_tokens` (probe). A line with
/// `type: error` is not read for the answer: Codex prints one for each
/// reconnect attempt, also in a run that then succeeds
/// (replies/codex/run-signed-out.json shows them).
///
/// Detection (plan HD-7, HD-8): only the tool's own error events are read:
/// `error`, `turn.failed` and an item of type `error`; never an agent
/// message, so an answer that talks of a limit or of a 401 is never taken
/// for one. The sign-out wording was recorded from codex-cli 0.169.0 with
/// no login; every limit and rate limit reply is invented, because none has
/// been seen, among them the structured field `limit` with `window` and
/// `resets_at` (seconds since 1970).
///
/// A mention reply or a recommendation (FR-131) runs the check's arguments,
/// `--sandbox read-only` and `--ephemeral` in the new folder: best-effort
/// isolation, which the owner accepted on 2026-12-03. Its shell and the MCP
/// servers in the account's configuration are not turned off; isolation is
/// not verified.
struct CodexTranslation: IsolatedHarnessTranslation {
    var usesOutputFile: Bool { true }

    func isolatedArguments(_ input: TranslationInput) -> [String] {
        arguments(input.with(purpose: .check))
    }

    func arguments(_ input: TranslationInput) -> [String] {
        let sandbox = input.purpose == .build ? "workspace-write" : "read-only"
        var arguments = [
            "exec", input.prompt, "--json", "--sandbox", sandbox, "--skip-git-repo-check", "--ephemeral",
            "-C", input.folder,
        ]
        if let file = input.outputFile { arguments += ["-o", file] }
        return arguments + HarnessTranslations.flags(model: ("-m", input.model), effort: nil)
    }

    func read(standardOutput: Data, outputFile: Data?) throws -> ToolAnswer {
        var usage = RunUsage.none
        for line in standardOutput.split(separator: UInt8(ascii: "\n")) {
            guard let event = HarnessTranslations.object(Data(line)) else { continue }
            switch event["type"] as? String {
            case "turn.failed": throw ToolFailure.reportedError
            case "turn.completed":
                usage = usage.adding(HarnessTranslations.usage(event["usage"]))
            default: continue
            }
        }
        guard let outputFile, let text = String(data: outputFile, encoding: .utf8) else {
            throw ToolFailure.unreadableOutput
        }
        return ToolAnswer(text: text, usage: usage)
    }

    /// The transcript of a run (FR-200), from its JSON lines:
    /// `thread.started`'s `thread_id`, and each `item.completed`: an
    /// `agent_message`'s text, a `command_execution`'s command and its
    /// `aggregated_output`, a `file_change`'s paths, an `mcp_tool_call` and
    /// its result, a `web_search`'s query, and an `error` item as a note.
    /// `turn.failed`'s message is a note too. The `error` lines Codex prints
    /// for each reconnect attempt are not kept, nor its reasoning or to-do
    /// items. With no agent message, the answer file, when there is one, is
    /// the agent's text.
    func transcript(standardOutput: Data, outputFile: Data?) -> HarnessTranscript {
        var transcript = HarnessTranscript()
        var read = false
        var answered = false
        for line in standardOutput.split(separator: UInt8(ascii: "\n")) {
            guard let event = HarnessTranslations.object(Data(line)) else { continue }
            read = true
            switch event["type"] as? String {
            case "thread.started":
                transcript.threadID = transcript.threadID ?? HarnessTranslations.string(event["thread_id"])
            case "turn.failed":
                if let message = HarnessTranslations.string((event["error"] as? [String: Any])?["message"]) {
                    transcript.entries.append(.init(.note, "The tool reported an error: \(message)"))
                }
            case "item.completed":
                guard let item = event["item"] as? [String: Any] else { continue }
                if item["type"] as? String == "command_execution", let raw = item["command"] as? String {
                    // Codex reports the shell wrapper too. Strip only the exact simple form.
                    let line = raw.wholeMatch(of: #/.*?/(?:zsh|bash|sh) -lc '([^']+)'/#).map { String($0.1) } ?? raw
                    transcript.commands.append(.init(line: line, exitStatus: item["exit_code"] as? Int))
                }
                let entries = Self.entries(of: item)
                answered = answered || entries.contains { $0.kind == .agent }
                transcript.entries += entries
            default:
                continue
            }
        }
        if !answered, let outputFile, let text = String(data: outputFile, encoding: .utf8),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            transcript.entries.append(.init(.agent, text))
            read = true
        }
        return read ? transcript : .unreadable
    }

    /// The entries one completed item shows.
    private static func entries(of item: [String: Any]) -> [HarnessTranscript.Entry] {
        let text = HarnessTranslations.text
        switch item["type"] as? String {
        case "agent_message":
            return HarnessTranslations.string(item["text"]).map { [.init(.agent, $0)] } ?? []
        case "command_execution":
            var entries: [HarnessTranscript.Entry] = []
            if let command = text(item["command"]) { entries.append(.init(.toolCall, "Command: \(command)")) }
            var result = text(item["aggregated_output"]) ?? ""
            if let code = text(item["exit_code"]) { result += (result.isEmpty ? "" : "\n") + "Exit code: \(code)" }
            if !result.isEmpty { entries.append(.init(.toolResult, result)) }
            return entries
        case "file_change":
            let changes = (item["changes"] as? [[String: Any]] ?? []).map { change in
                [text(change["kind"]), text(change["path"])].compactMap { $0 }.joined(separator: " ")
            }
            return changes.isEmpty ? [] : [.init(.toolCall, "File change: " + changes.joined(separator: "; "))]
        case "mcp_tool_call":
            let name = [text(item["server"]), text(item["tool"])].compactMap { $0 }.joined(separator: ".")
            var entries: [HarnessTranscript.Entry] = [
                .init(.toolCall, "Tool \(name)" + (text(item["arguments"]).map { ": \($0)" } ?? "")),
            ]
            if let result = text(item["result"]) ?? text(item["error"]) { entries.append(.init(.toolResult, result)) }
            return entries
        case "web_search":
            return text(item["query"]).map { [.init(.toolCall, "Web search: \($0)")] } ?? []
        case "error":
            return HarnessTranslations.string(item["message"])
                .map { [.init(.note, "The tool reported an error: \($0)")] } ?? []
        default:
            return []
        }
    }

    // MARK: Limit and sign-out

    var testedToolVersions: [String] { ["0.169.0"] }
    var rules: [DetectorRule] {
        [
            DetectorRule(
                name: "an error event with 401 Unauthorized is a sign-out",
                replyFile: "run-signed-out.json", basis: .recordedNoLogin),
            DetectorRule(
                name: "an error event whose limit field names a window is a limit, with its resets_at",
                replyFile: "run-limit-five-hour.json", basis: .invented),
            DetectorRule(
                name: "five-hour limit with no reset time",
                replyFile: "run-limit-five-hour-no-reset.json", basis: .invented),
            DetectorRule(
                name: "an error event naming a window's limit in words is a limit; no time stated, no reset",
                replyFile: "run-limit-weekly-text.json", basis: .invented),
            DetectorRule(
                name: "an error event with a 429 or a rate limit and no window is a short rate limit",
                replyFile: "run-rate-limited.json", basis: .invented),
            DetectorRule(
                name: "any other error is a failure, and an agent message is never read",
                replyFile: "run-failed.json", basis: .invented),
        ]
    }

    static let signedOutPhrases = ["401 unauthorized"]

    func outcome(of evidence: RunEvidence, at now: Date) -> RunOutcome {
        guard case .process(let run) = evidence, run.endedByItself else { return .failed }
        let events = ReplyReading.jsonObjects(in: run.outputText)
        guard !events.isEmpty else {
            return run.exitedZero
                ? .failed
                : ReplyReading.outcome(
                    errorText: run.outputText + "\n" + run.errorText, signedOutPhrases: Self.signedOutPhrases)
        }
        // Codex prints error events while it reconnects, also in a run that
        // then succeeds (replies/codex/run-signed-out.json shows them): a run
        // that exited 0 with no failed turn is never read.
        let turnFailed = events.contains { $0["type"] as? String == "turn.failed" }
        if run.exitedZero && !turnFailed { return .failed }
        var messages: [String] = []
        var window: String?
        var reset: Date?
        for event in events {
            switch event["type"] as? String {
            case "error":
                if let message = event["message"] as? String { messages.append(message) }
                if let limit = event["limit"] as? [String: Any] {
                    window = window ?? limit["window"] as? String
                    reset = reset ?? ReplyReading.time(fromSeconds: limit["resets_at"])
                }
            case "turn.failed":
                if let message = (event["error"] as? [String: Any])?["message"] as? String {
                    messages.append(message)
                }
            case "item.completed":
                if let item = event["item"] as? [String: Any], item["type"] as? String == "error",
                    let message = item["message"] as? String
                {
                    messages.append(message)
                }
            default:
                break
            }
        }
        if messages.isEmpty && window == nil {
            return .failed
        }
        return ReplyReading.outcome(
            errorText: messages.joined(separator: "\n"), signedOutPhrases: Self.signedOutPhrases,
            structuredWindow: window, structuredReset: reset)
    }

    func failureDetail(_ run: ToolRunRecord) -> String? {
        let events = ReplyReading.jsonObjects(in: run.outputText)
        var turnFailedMessage: String?
        var errorEventMessage: String?
        for event in events {
            switch event["type"] as? String {
            case "turn.failed":
                if let message = HarnessTranslations.trimmedNonEmpty((event["error"] as? [String: Any])?["message"]) {
                    turnFailedMessage = message
                }
            case "error":
                if let message = HarnessTranslations.trimmedNonEmpty(event["message"]) {
                    errorEventMessage = message
                }
            case "item.completed":
                if let item = event["item"] as? [String: Any], item["type"] as? String == "error",
                   let message = HarnessTranslations.trimmedNonEmpty(item["message"]) {
                    errorEventMessage = message
                }
            default:
                break
            }
        }
        return turnFailedMessage ?? errorEventMessage ?? HarnessTranslations.defaultFailureDetail(run)
    }
}
