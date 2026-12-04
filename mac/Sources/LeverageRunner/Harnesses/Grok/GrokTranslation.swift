import Foundation
import LeverageKit

/// Grok Build, the harness `grok` (PV-2): its command line, the reading of
/// its output, and its limit and sign-out rules (FR-068). It has never run
/// a prompt on this Mac (not signed in), so every flag here is `help`. One
/// sign-in for the Mac (CL-21).
///
/// The check: `grok -p <prompt> --cwd <folder>`. A review adds
/// `--permission-mode plan` and a build `--permission-mode acceptEdits`;
/// `-m` when set. Never `--always-approve` or `bypassPermissions`.
///
/// The output is read as plain text on purpose: `--output-format json` is
/// listed but its shape has never been seen, and the marker lines need
/// only text. Tokens are 0. The run failed when the exit is not 0, or the
/// text is the signed-out answer `grok models` gives.
///
/// Detection (plan HD-7, HD-8): the agent's answer and the tool's own words
/// are not told apart by any field: the standard output is the agent's
/// answer and is never read, so no task text or tool output the agent
/// repeats can fake a limit or a sign-out. Only the standard error of a run
/// that exited by itself with a status other than 0 is read: a run that
/// exited 0 gave an answer, whatever it says. `grok -p` has never been run
/// signed out (HD-8): the sign-out reply puts "You are not authenticated.",
/// which `grok models` printed on this Mac, on standard error; if the real
/// tool prints it on standard output, the run reads as failed and the
/// status command (`grok models`) finds the sign-out. The limit and rate
/// limit replies are invented.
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
        var arguments = ["-p", input.prompt, "--cwd", input.folder]
        switch input.purpose {
        case .check: break
        case .review: arguments += ["--permission-mode", "plan"]
        case .build: arguments += ["--permission-mode", "acceptEdits"]
        }
        return arguments + HarnessTranslations.flags(model: ("-m", input.model), effort: nil)
    }

    func read(standardOutput: Data, outputFile: Data?) throws -> ToolAnswer {
        guard let text = String(data: standardOutput, encoding: .utf8) else { throw ToolFailure.unreadableOutput }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(Self.signedOutText) {
            throw ToolFailure.reportedError
        }
        return ToolAnswer(text: text, usage: .none)
    }

    /// The transcript of a run (FR-200): the plain text it prints is one
    /// agent entry. It names no thread id and shows no tool call apart
    /// from the text. Output that is not UTF-8, or is empty, gives nothing.
    func transcript(standardOutput: Data, outputFile: Data?) -> HarnessTranscript {
        guard let text = String(data: standardOutput, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return .unreadable }
        return HarnessTranscript(entries: [.init(.agent, text)])
    }

    // MARK: Limit and sign-out

    var testedToolVersions: [String] { [] }
    var rules: [DetectorRule] {
        [
            DetectorRule(
                name: "a failed run saying \"You are not authenticated.\" on standard error is a sign-out",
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
        ]
    }

    static let signedOutPhrases = ["you are not authenticated"]

    func outcome(of evidence: RunEvidence, at now: Date) -> RunOutcome {
        guard case .process(let run) = evidence, run.endedByItself, !run.exitedZero else { return .failed }
        return ReplyReading.outcome(errorText: run.errorText, signedOutPhrases: Self.signedOutPhrases)
    }
}
