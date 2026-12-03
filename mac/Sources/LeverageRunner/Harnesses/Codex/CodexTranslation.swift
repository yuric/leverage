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
}
