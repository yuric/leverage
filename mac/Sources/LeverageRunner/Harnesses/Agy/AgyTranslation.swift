import Foundation
import LeverageKit

/// Antigravity, the harness `agy`, which runs Gemini logins (PV-2): its
/// command line, the reading of its output, and its limit and sign-out
/// rules (FR-068). One sign-in for the Mac: no account variable.
///
/// The check: `agy -p <prompt> --output-format json --print-timeout <n>s`
/// (probe). A review adds `--mode plan` and a build `--mode accept-edits`
/// (help); `--model` and `--effort` when set (help). The folder is the
/// process's own: `agy` has no folder flag.
///
/// WP11's step 0 ran the "ready" prompt in `--mode plan`: it answered with a
/// plan to approve, not the word. So plan mode does not answer a plain
/// prompt: the harness descriptor says it cannot review, and
/// `RunnerConfiguration` refuses a Reviewer on it (CL-8).
///
/// The answer is `response`; the run failed when the exit is not 0 or
/// `status` is not `SUCCESS`; tokens are `usage.input_tokens` plus
/// `usage.output_tokens` (probe).
///
/// Detection (plan HD-7, HD-8): only a run that did not succeed is read,
/// and only its `error` field. No reply of a signed-out, limited or
/// rate-limited agy has been seen (L621): the sign-out reply follows the
/// observed shape of a successful one, and the rest are invented.
///
/// A mention reply or a recommendation (FR-131) runs the check's arguments,
/// with no mode, since `--mode plan` answers with a plan to approve. The
/// owner wants Antigravity to reply (2026-12-03), knowing that no flag turns
/// off its file and shell tools, hooks or plugins: it runs with the owner's
/// own Antigravity settings, so a reply runs with full tools in an empty
/// temporary folder. Isolation is best-effort and not verified.
struct AgyTranslation: IsolatedHarnessTranslation {
    var usesOutputFile: Bool { false }

    func isolatedArguments(_ input: TranslationInput) -> [String] {
        arguments(input.with(purpose: .check))
    }

    func arguments(_ input: TranslationInput) -> [String] {
        var arguments = ["-p", input.prompt, "--output-format", "json", "--print-timeout", "\(input.timeoutSeconds)s"]
        switch input.purpose {
        case .check: break
        case .review: arguments += ["--mode", "plan"]
        case .build: arguments += ["--mode", "accept-edits"]
        }
        return arguments
            + HarnessTranslations.flags(model: ("--model", input.model), effort: ("--effort", input.effort))
    }

    func read(standardOutput: Data, outputFile: Data?) throws -> ToolAnswer {
        guard let result = HarnessTranslations.object(standardOutput) else { throw ToolFailure.unreadableOutput }
        guard result["status"] as? String == "SUCCESS" else { throw ToolFailure.reportedError }
        guard let text = result["response"] as? String else { throw ToolFailure.unreadableOutput }
        return ToolAnswer(text: text, usage: HarnessTranslations.usage(result["usage"]))
    }

    // MARK: Limit and sign-out

    var testedToolVersions: [String] { [] }
    var rules: [DetectorRule] {
        [
            DetectorRule(
                name: "an error saying it is not signed in or not authenticated is a sign-out",
                replyFile: "run-signed-out.json", basis: .madeFromObserved),
            DetectorRule(
                name: "an error naming a window's limit or quota is a limit, with the time it states",
                replyFile: "run-limit-per-model.json", basis: .invented),
            DetectorRule(
                name: "an error with RESOURCE_EXHAUSTED or a rate limit and no window is a short rate limit",
                replyFile: "run-rate-limited.json", basis: .invented),
            DetectorRule(
                name: "any other error is a failure",
                replyFile: "run-failed.json", basis: .invented),
        ]
    }

    static let signedOutPhrases = ["not signed in", "not authenticated"]

    func outcome(of evidence: RunEvidence, at now: Date) -> RunOutcome {
        guard case .process(let run) = evidence, run.endedByItself else { return .failed }
        guard let reply = ReplyReading.jsonObjects(in: run.outputText).last else {
            return run.exitedZero
                ? .failed
                : ReplyReading.outcome(
                    errorText: run.outputText + "\n" + run.errorText, signedOutPhrases: Self.signedOutPhrases)
        }
        if reply["status"] as? String == "SUCCESS" && run.exitedZero { return .failed }
        let error = reply["error"] as? String ?? ""
        let errorText = error.isEmpty ? run.errorText : error
        return ReplyReading.outcome(errorText: errorText, signedOutPhrases: Self.signedOutPhrases)
    }
}
