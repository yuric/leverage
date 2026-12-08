import Foundation
import LeverageKit

/// Grok Build, the harness `grok` (PV-2): its command line, the reading of
/// its output, and its limit and sign-out rules (FR-068). It has never run
/// a prompt on this Mac (not signed in), so every flag here is `help`. One
/// sign-in for the Mac (CL-21).
///
/// The check: `grok -p <prompt> --cwd <folder> --output-format json`. A
/// review adds `--permission-mode plan` and a build `--permission-mode
/// acceptEdits`; `-m` when set. Never `--always-approve` or
/// `bypassPermissions`.
///
/// The output (`--output-format json`, grok 1.0.100's help) is the one
/// object xAI's headless guide documents (grok-build 2bdd1d6,
/// `14-headless-mode.md`, "json"): the answer in `text`, the session in
/// `sessionId`, and, when the prompt reached the model, `usage` with
/// uncached `input_tokens`, `output_tokens` and the two cache buckets. An
/// answer without `usage` reports zero tokens (`RunUsage.none`, as for any
/// harness whose output gives none); `usage_is_incomplete` marks usage that
/// may miss nested subagents, and what is there is read. Its cost is
/// never read: a login is charged nothing (CL-11). A failure prints
/// `{"type":"error","message":…}` and exits non-zero. The shape has never
/// been seen from the real tool on this Mac.
///
/// Detection (plan HD-7, HD-8): the agent's answer is never read for a
/// limit or a sign-out, so no task text or tool output the agent repeats
/// can fake one. Only a run that exited by itself with a status other than
/// 0 is read: its standard error and the message of the tool's own error
/// object. Grok's real limit words have not been seen (HD-8): the limit
/// words are matched broadly and their replies invented. Only a line of
/// standard error, or the final error object's message, that begins with "You are
/// not authenticated" followed by end of line or `.`, `:`, or `!` (what `grok models`
/// printed signed out) is a
/// sign-out; the same words inside another program's message, such as
/// `gh: You are not authenticated` or `You are not authenticated with GitHub`,
/// and any other failure are left to the
/// sign-in probe. A failure no rule names is noted as "Grok stopped: <exit
/// code>".
///
/// A mention reply or a recommendation (FR-131) runs the review's arguments,
/// passing `--permission-mode plan`: best-effort isolation, which the owner
/// wants for Grok (2026-12-03). Plan mode answered a plain prompt in one
/// maintainer run on 2026-12-03 (grok 1.0.100); whether it turns every tool
/// off is not verified, and its headless guide keeps MCP meta-tools.
struct GrokTranslation: IsolatedHarnessTranslation {
    static let signedOutText = "You are not authenticated."

    var usesOutputFile: Bool { false }

    func isolatedArguments(_ input: TranslationInput) -> [String] {
        arguments(input.with(purpose: .review))
    }

    func arguments(_ input: TranslationInput) -> [String] {
        var arguments = ["-p", input.prompt, "--cwd", input.folder, "--output-format", "json"]
        switch input.purpose {
        case .check: break
        case .review: arguments += ["--permission-mode", "plan"]
        case .build: arguments += ["--permission-mode", "acceptEdits"]
        }
        return arguments + HarnessTranslations.flags(model: ("-m", input.model), effort: nil)
    }

    func read(standardOutput: Data, outputFile: Data?) throws -> ToolAnswer {
        // The last JSON object, as the transcript reads it: a line of text
        // before it (an update notice, say) does not hide the answer.
        let text = String(decoding: standardOutput, as: UTF8.self)
        guard let result = ReplyReading.jsonObjects(in: text).last else {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(Self.signedOutText) {
                throw ToolFailure.reportedError
            }
            throw ToolFailure.unreadableOutput
        }
        if result["type"] as? String == "error" { throw ToolFailure.reportedError }
        guard let text = result["text"] as? String else { throw ToolFailure.unreadableOutput }
        return ToolAnswer(text: text, usage: Self.usage(result["usage"]))
    }

    /// The headless `usage` object: uncached input, output and the two
    /// cache buckets. Reasoning tokens are part of the output already
    /// (`total_tokens` adds the four), so they are not added again.
    static func usage(_ value: Any?) -> RunUsage {
        guard let usage = value as? [String: Any] else { return .none }
        let count = HarnessTranslations.count
        return RunUsage(
            inputTokens: count(usage["input_tokens"]), outputTokens: count(usage["output_tokens"]),
            cacheReadTokens: count(usage["cache_read_input_tokens"]),
            cacheWriteTokens: count(usage["cache_creation_input_tokens"]))
    }

    /// The transcript of a run (FR-200): the JSON object's `text` is one
    /// agent entry and its `sessionId` the thread id; the tool's error
    /// object is a note. It shows no tool call. Output that is no such
    /// object gives nothing.
    func transcript(standardOutput: Data, outputFile: Data?) -> HarnessTranscript {
        guard let reply = ReplyReading.jsonObjects(in: String(decoding: standardOutput, as: UTF8.self)).last else {
            return .unreadable
        }
        var transcript = HarnessTranscript(threadID: HarnessTranslations.string(reply["sessionId"]))
        if let text = HarnessTranslations.string(reply["text"]) {
            transcript.entries.append(.init(.agent, text))
        }
        if reply["type"] as? String == "error", let message = HarnessTranslations.string(reply["message"]) {
            transcript.entries.append(.init(.note, "The tool reported an error: \(message)"))
        }
        return transcript
    }

    // MARK: Limit and sign-out

    var testedToolVersions: [String] { [] }
    var rules: [DetectorRule] {
        [
            DetectorRule(
                name: "a failed run whose error says it is not authenticated is a sign-out",
                replyFile: "run-signed-out.json", basis: .madeFromObserved),
            DetectorRule(
                name: "a failed run naming a window's limit on standard error is a limit, with the time it states",
                replyFile: "run-limit-spend.json", basis: .invented),
            DetectorRule(
                name: "a failed run with a 429 or a rate limit and no window is a short rate limit",
                replyFile: "run-rate-limited.json", basis: .invented),
            DetectorRule(
                name: "a run that exited 0 is never read, whatever the answer says",
                replyFile: "run-failed.json", basis: .invented),
            DetectorRule(
                name: "a failed run whose words no rule names is a failure, noted as \"Grok stopped: <exit code>\"",
                replyFile: "run-unrecognised.json", basis: .invented),
        ]
    }

    /// The words `grok models` printed signed out on this Mac, matched only
    /// at the start of a line of standard error or of the final error object's
    /// message, trimmed, in any case, and followed by end of line or `.`, `:`,
    /// or `!`. Any other failure — a 401 from an MCP server, another program's
    /// "You are not authenticated" inside a longer message, or a phrase like
    /// "You are not authenticated with GitHub" — is a plain failure, after which
    /// the sign-in probe (`grok models`) decides: with one Grok login per Mac a
    /// wrong sign-out would stop all Grok work.
    static let signedOutStart = "you are not authenticated"

    func outcome(of evidence: RunEvidence, at now: Date) -> RunOutcome {
        guard case .process(let run) = evidence, run.endedByItself, !run.exitedZero else { return .failed }
        if Self.signedOut(run) { return .signedOut }
        // No sign-out phrase: the shared reading would match it anywhere.
        return ReplyReading.outcome(errorText: Self.errorText(of: run), signedOutPhrases: [])
    }

    /// True when a line of standard error, or the message of the tool's own
    /// final error object, begins with Grok's signed-out words followed by end
    /// of line or `.`, `:`, or `!`.
    static func signedOut(_ run: ToolRunRecord) -> Bool {
        (run.errorText.split(whereSeparator: \.isNewline).map(String.init) + errorMessages(of: run)).contains {
            Self.isSignedOutLine($0)
        }
    }

    static func isSignedOutLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.hasPrefix(signedOutStart) else { return false }
        let rest = trimmed.dropFirst(signedOutStart.count)
        guard let next = rest.first else { return true }
        return next == "." || next == ":" || next == "!" || next.isNewline
    }

    /// The message of the tool's own final error object on standard output;
    /// never an earlier JSON line or the agent's answer.
    static func errorMessages(of run: ToolRunRecord) -> [String] {
        guard let last = ReplyReading.jsonObjects(in: run.outputText).last,
              last["type"] as? String == "error",
              let message = HarnessTranslations.string(last["message"])
        else { return [] }
        return [message]
    }

    /// Standard error and the message of the tool's own error object on
    /// standard output; never the agent's answer.
    static func errorText(of run: ToolRunRecord) -> String {
        ([run.errorText] + errorMessages(of: run)).joined(separator: "\n")
    }

    func stoppedNote(_ run: ToolRunRecord) -> String? {
        guard run.endedByItself, case .exited(let code) = run.termination, code != 0,
              outcome(of: .process(run), at: Date()) == .failed else { return nil }
        return "Grok stopped: \(code)"
    }

    func failureDetail(_ run: ToolRunRecord) -> String? {
        if let message = Self.errorMessages(of: run).last.flatMap({ HarnessTranslations.trimmedNonEmpty($0) }) {
            return message
        }
        return HarnessTranslations.lastNonEmptyLine(in: run.errorText)
            ?? HarnessTranslations.defaultFailureDetail(run)
    }
}
