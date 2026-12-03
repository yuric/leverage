import Foundation
import LeverageKit

/// The prompt frame of an eval suite: the prompt the product sends for the
/// suite's job, with the nonce, the role file or job rules, the rule's
/// instruction and every piece of task text replaced by a placeholder. It is
/// rendered by the same `JobPrompts` functions a claimed job uses, with no
/// model call and no server, so the text around a case is exactly the
/// product's (ADR 0013).
///
/// `evals/<suite>/prompt-frame.txt` holds the committed copy and its SHA-256
/// is each recorded result's `prompt_frame_sha256`. The instruction, the
/// role file and the job rules are bound by their own hashes, so they are
/// placeholders here. What the hash adds is the product's fixed wording: the
/// marker lines, the quote blocks, the framing sentences and the answer form.
///
/// The frame shows one example value where a case's own value is an enum
/// (a criterion's kind and state, an action's kind and position). It is made
/// for a rule that does not let the checker answer NOT_APPLICABLE, which is
/// what the shipped specific-details rule's scope gives.
enum EvalFrame {
    static let nonce = "{{NONCE}}"
    static let roleOrRules = "{{ROLE_FILE_OR_JOB_RULES}}"
    static let instruction = "{{INSTRUCTION}}"

    /// The frame of a suite's prompt, without a final newline.
    static func render(_ suite: EvalRun.Suite) -> String {
        switch suite {
        case .specificDetails:
            return JobPrompts.check(
                material: CheckMaterial(
                    roleFile: roleOrRules, instruction: instruction, moment: RuleHook.taskBeforeReady.momentName,
                    mayAnswerNotApplicable: false,
                    contract: CheckContract(
                        title: "{{TITLE}}", details: "{{DETAILS}}",
                        criteria: [.init(text: "{{CRITERION_TEXT}}", kind: .build)])),
                nonce: nonce)
        case .approvesActions:
            return JobPrompts.approval(
                material: ApprovalMaterial(
                    roleFile: roleOrRules, instruction: instruction,
                    action: .init(kind: .publish, description: "{{ACTION_DESCRIPTION}}", position: 1),
                    contract: ActionJobContract(
                        title: "{{TITLE}}", details: "{{DETAILS}}",
                        criteria: [.init(text: "{{CRITERION_TEXT}}", kind: .build)],
                        actions: [.init(kind: .publish, description: "{{ACTION_DESCRIPTION}}")]),
                    quoted: [
                        .init(label: .handoffNote, text: "{{HANDOFF_NOTE}}"),
                        .init(label: .reviewNotes, text: "{{REVIEW_NOTES}}"),
                        .init(label: .evidence, text: "{{EVIDENCE}}"),
                    ]),
                nonce: nonce)
        }
    }

    /// `LeverageRunner eval frame --suite <suite>`: prints the frame. It
    /// reads no environment and starts no tool.
    static func run(arguments: [String], write: (String) -> Void) -> Int32 {
        guard arguments.count == 2, arguments[0] == "--suite" else {
            write("eval: refused: usage: LeverageRunner eval frame --suite <specific-details|approves-actions>")
            return EvalRun.exitCode
        }
        guard let suite = EvalRun.Suite(rawValue: arguments[1]) else {
            write("eval: refused: unknown suite \(arguments[1])")
            return EvalRun.exitCode
        }
        write(render(suite))
        return 0
    }
}
