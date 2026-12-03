import Foundation
import LeverageKit
import Testing

@testable import LeverageRunner

// The prompt frame of each eval suite: the check or approval prompt the
// product sends, with every piece of a case and of the shipped wording
// replaced by a placeholder. The committed copy under evals/<suite>/ is what
// the recorded results are bound to (`prompt_frame_sha256`), so this suite
// fails when the prompt the product would send no longer matches it.
@Suite("Eval prompt frames")
struct EvalFrameTests {
    /// The repository's root, from this file's place in it.
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func committed(_ suite: EvalRun.Suite) throws -> String {
        try String(
            contentsOf: root.appendingPathComponent("evals/\(suite.rawValue)/prompt-frame.txt"), encoding: .utf8)
    }

    @Test("the committed frame is what the product's prompt code renders now", arguments: EvalRun.Suite.allCases)
    func committedFrameIsCurrent(suite: EvalRun.Suite) throws {
        let committed = try Self.committed(suite)
        #expect(committed == EvalFrame.render(suite) + "\n",
                "evals/\(suite.rawValue)/prompt-frame.txt is stale: run `LeverageRunner eval frame --suite \(suite.rawValue)` and rerun the suite")
    }

    @Test("a frame holds the product's own wording and only placeholders where a case or the rule goes")
    func frameHoldsPlaceholders() {
        let check = EvalFrame.render(.specificDetails)
        #expect(check.hasPrefix("LEVERAGE CHECK\n\n{{ROLE_FILE_OR_JOB_RULES}}"))
        #expect(check.contains("The rule:\n{{INSTRUCTION}}"))
        #expect(check.contains("When it is checked: \(RuleHook.taskBeforeReady.momentName)"))
        #expect(check.contains("<<<LEVERAGE-QUOTE-{{NONCE}} contract>>>"))
        #expect(check.contains("Title: {{TITLE}}"))
        #expect(check.contains("<PASSED or FAILED>"))
        let approval = EvalFrame.render(.approvesActions)
        #expect(approval.hasPrefix("LEVERAGE APPROVAL\n\n{{ROLE_FILE_OR_JOB_RULES}}"))
        #expect(approval.contains("<<<LEVERAGE-QUOTE-{{NONCE}} action>>>"))
        for label in ["handoff_note", "review_notes", "evidence"] {
            #expect(approval.contains("<<<LEVERAGE-QUOTE-{{NONCE}} \(label)>>>"))
        }
        #expect(approval.contains("LEVERAGE-DECISION-{{NONCE}}: <APPROVE, STOP or ASK_OWNER>"))
    }

    @Test("the frame command prints the frame and needs no tool, no switch and no inputs")
    func frameCommand() async {
        let lines = LockedLines()
        for suite in EvalRun.Suite.allCases {
            let status = await EvalRun.run(
                arguments: ["frame", "--suite", suite.rawValue], environment: [:], write: { lines.add($0) })
            #expect(status == 0)
            #expect(lines.last == EvalFrame.render(suite))
        }
    }

    @Test("the frame command refuses an unknown suite")
    func frameCommandRefusesUnknownSuite() async {
        let lines = LockedLines()
        let status = await EvalRun.run(
            arguments: ["frame", "--suite", "no-such-suite"], environment: [:], write: { lines.add($0) })
        #expect(status == EvalRun.exitCode)
        #expect(lines.last?.hasPrefix("eval: refused:") == true)
    }

    final class LockedLines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var last: String? { lock.withLock { lines.last } }
    }
}
