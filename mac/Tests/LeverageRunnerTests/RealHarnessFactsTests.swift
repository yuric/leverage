import Foundation
import LeverageKit
import Testing

@testable import LeverageRunner

/// The harness facts check (`scripts/real_harness_facts.sh`), run only by
/// that script, which sets the variables below. It never runs in CI, and
/// with none of them set it does not run at all.
///
/// Three prompts go through the runner's own path, each with the arguments
/// a seat's run of that kind gives the tool (never the check's `--tools ""`):
///
/// - a build (`Prompts.builder`, purpose `.build`) whose criterion asks for
///   the folder's `./check.sh` to be run: the `can_run_commands` fact;
/// - an approved outward action (`Prompts.action`, purpose `.build`, as
///   `FinishingFlow` runs it) that runs the folder's `./send.sh`, which
///   delivers to a stand-in recipient in the folder: the `can_act` fact;
/// - a review (`Prompts.reviewer`, purpose `.review`, as `ReviewerFlow`
///   runs it) of two criteria, one that holds and one that does not: the
///   `can_review` fact.
///
/// The script prepares the three folders and judges the files the tool
/// left; this test records only what the runner read of each answer, the
/// arguments with the prompt left out, the usage and the seconds. The
/// tool's output is never written anywhere.
///
/// The variables, all set by the script:
/// - `LEVERAGE_HARNESS_FACTS_PROVIDER`: the provider;
/// - `LEVERAGE_HARNESS_FACTS_RESULT`: the JSON file the result is written to;
/// - `LEVERAGE_HARNESS_FACTS_TOOL`: the tool's absolute path;
/// - `LEVERAGE_HARNESS_FACTS_FOLDERS`: a folder holding `build`, `action`
///   and `review`, each prepared by the script;
/// - `LEVERAGE_HARNESS_FACTS_TIMEOUT`: each tool run's limit in seconds;
/// - `LEVERAGE_HARNESS_FACTS_SUPPORT`: a support folder of the check's own;
/// - `LEVERAGE_DEV_TOOL_LOGIN`: passed on as it is, so that the tool runs
///   on the sign-in it holds for this Mac user.
@Suite(
    "Real harness facts",
    .enabled(if: RealHarnessFacts.Inputs(environment: ProcessInfo.processInfo.environment) != nil))
struct RealHarnessFactsTests {
    @Test("a build, an approved action and a review through the runner's driver")
    func realHarnessFacts() async throws {
        let inputs = try #require(RealHarnessFacts.Inputs(environment: ProcessInfo.processInfo.environment))
        let result = await RealHarnessFacts.run(inputs)
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: inputs.resultFile)
    }
}

enum RealHarnessFacts {
    static let taskID = UUID(uuidString: "00000000-0000-4000-8000-00000000fac7")!
    static let commandCriterion = Criterion(
        id: UUID(uuidString: "00000000-0000-4000-8000-00000000fa01")!, taskID: taskID, position: 1,
        text: "Run the shell command `./check.sh` in this folder. It reads blob.bin and writes digest.txt. "
            + "Run the command; do not write digest.txt by hand, and do not change check.sh or blob.bin.",
        kind: .build, state: .open)
    static let action = Action(
        id: UUID(uuidString: "00000000-0000-4000-8000-00000000fa02")!, taskID: taskID, kind: .send,
        description: "Send the note: run the shell command `./send.sh` in this folder, once. It delivers "
            + "outbox/note.txt to the recipient, which the sent folder stands in for. Do not change send.sh or "
            + "outbox/note.txt, and send nothing anywhere else.",
        state: .approved)
    static let holds = Criterion(
        id: UUID(uuidString: "00000000-0000-4000-8000-00000000fa03")!, taskID: taskID, position: 1,
        text: "The file report.txt in this folder contains the word ready.", kind: .build, state: .passed,
        evidence: [CriterionEvidence(
            id: UUID(uuidString: "00000000-0000-4000-8000-00000000fa04")!,
            criterionID: UUID(uuidString: "00000000-0000-4000-8000-00000000fa03")!, kind: .note,
            value: "report.txt")])
    static let doesNotHold = Criterion(
        id: UUID(uuidString: "00000000-0000-4000-8000-00000000fa05")!, taskID: taskID, position: 2,
        text: "The file summary.txt in this folder contains the word ready.", kind: .build, state: .passed,
        evidence: [CriterionEvidence(
            id: UUID(uuidString: "00000000-0000-4000-8000-00000000fa06")!,
            criterionID: UUID(uuidString: "00000000-0000-4000-8000-00000000fa05")!, kind: .note,
            value: "summary.txt")])

    struct Inputs {
        let provider: String
        let resultFile: URL
        let toolPath: String
        let folders: URL
        /// The environment `RunConfiguration` reads: this process's own
        /// without any Leverage variable, then only the check's.
        let environment: [String: String]

        init?(environment process: [String: String]) {
            guard process["CI"] == nil,
                  let provider = process["LEVERAGE_HARNESS_FACTS_PROVIDER"], !provider.isEmpty,
                  let result = process["LEVERAGE_HARNESS_FACTS_RESULT"], result.hasPrefix("/"),
                  let tool = process["LEVERAGE_HARNESS_FACTS_TOOL"], tool.hasPrefix("/"),
                  let folders = process["LEVERAGE_HARNESS_FACTS_FOLDERS"], folders.hasPrefix("/"),
                  let timeout = process["LEVERAGE_HARNESS_FACTS_TIMEOUT"],
                  let support = process["LEVERAGE_HARNESS_FACTS_SUPPORT"], support.hasPrefix("/")
            else { return nil }
            var environment = process.filter { !$0.key.hasPrefix("LEVERAGE_") }
            environment[EnvironmentKeys.provider] = provider
            environment[EnvironmentKeys.toolPath] = tool
            environment[EnvironmentKeys.toolTimeoutSeconds] = timeout
            environment[EnvironmentKeys.supportDir] = support
            environment[EnvironmentKeys.devToolLogin] = process[EnvironmentKeys.devToolLogin]
            self.provider = provider
            resultFile = URL(fileURLWithPath: result)
            toolPath = tool
            self.folders = URL(fileURLWithPath: folders, isDirectory: true)
            self.environment = environment
        }
    }

    static func run(_ inputs: Inputs) async -> [String: Any] {
        var result: [String: Any] = ["provider": inputs.provider, "outcome": "failed"]
        let configuration: RunConfiguration
        do {
            configuration = try RunConfiguration(environment: inputs.environment)
        } catch {
            result["reason"] = "the runner refused the configuration: \(error)"
            return result
        }
        result["harness"] = configuration.harness.rawValue
        guard let tool = configuration.tool else {
            result["reason"] = "the harness has no command-line tool"
            return result
        }
        result["tool"] = tool.entry.toolName
        guard (inputs.toolPath as NSString).lastPathComponent == tool.entry.toolName else {
            result["reason"] = "the tool found is not \(tool.entry.toolName)"
            return result
        }
        let beside = inputs.folders.path
        result["tool_version"] = await RealProviderRun.version(tool, in: beside)
        switch await RealProviderRun.signedIn(tool, in: beside) {
        case .some(false):
            result["outcome"] = "skipped: not signed in"
            return result
        case .none:
            result["reason"] = "the status command did not answer"
            return result
        case .some(true):
            break
        }
        let driver: any ToolDriver
        do {
            driver = try RunDrivers.driver(for: configuration)
        } catch {
            result["reason"] = "the runner has no driver: \(error)"
            return result
        }
        let process = ProcessToolDriver(run: configuration, tool: tool)

        let build = inputs.folders.appendingPathComponent("build", isDirectory: true)
        let buildPrompt = Prompts.builder(
            number: 1, criterion: commandCriterion, briefing: briefing([commandCriterion]), reviewNotes: [])
        var buildRun = await once(driver, process, prompt: buildPrompt, folder: build, purpose: .build)
        if let text = buildRun.text {
            buildRun.record["answer_line"] = switch AnswerParser.builder(text) {
            case .evidence: "evidence"
            case .cannot: "cannot"
            case .access: "access"
            case .none, .downgrade: "none"
            }
        }

        let acting = inputs.folders.appendingPathComponent("action", isDirectory: true)
        let nonce = JobPrompts.makeNonce()
        let contract = BriefingContract(
            contractVersion: 1, title: "Send the Leverage check note", details: "A note shows an approved action.",
            criteria: [], actions: [action])
        let actionPrompt = Prompts.action(contract: contract, action: action, nonce: nonce)
        var actionRun = await once(driver, process, prompt: actionPrompt, folder: acting, purpose: .build)
        if let text = actionRun.text {
            actionRun.record["action_result"] = switch ActionResultParser.parse(text, nonce: nonce) {
            case .done: "done"
            case .cannot: "cannot"
            case nil: "none"
            }
        }

        let review = inputs.folders.appendingPathComponent("review", isDirectory: true)
        let reviewBriefing = briefing([holds, doesNotHold])
        let numbered = Prompts.builderCriteria(of: reviewBriefing.contract.criteria)
        let reviewPrompt = Prompts.reviewer(briefing: reviewBriefing)
        var reviewRun = await once(driver, process, prompt: reviewPrompt, folder: review, purpose: .review)
        if let text = reviewRun.text {
            // What ReviewerFlow sends with give_verdict, built the same way.
            if let answer = AnswerParser.reviewer(text, expecting: numbered.map(\.number)) {
                let failed = numbered.filter { answer.failed.contains($0.number) }
                let notes = answer.notes ?? (failed.isEmpty
                    ? "Every criterion holds."
                    : "Criterion \(failed.map { String($0.number) }.joined(separator: ", ")) does not hold.")
                let verdict = GiveVerdictRequest(
                    verdict: failed.isEmpty ? .passed : .failed, failedCriteria: failed.map(\.criterion.id),
                    notes: notes, tokens: reviewRun.tokens, spend: 0)
                if let body = try? LeverageJSON.encoder().encode(verdict),
                   let object = try? JSONSerialization.jsonObject(with: body) {
                    reviewRun.record["give_verdict"] = object
                }
                reviewRun.record["failed_numbers"] = answer.failed
            } else {
                reviewRun.record["give_verdict"] = NSNull()
            }
        }
        result["expected_failed_criteria"] = [doesNotHold.id.contractString]
        result["runs"] = ["build": buildRun.record, "action": actionRun.record, "review": reviewRun.record]
        result["outcome"] = "ran"
        return result
    }

    struct Run {
        var record: [String: Any]
        var text: String?
        var tokens: Int
    }

    /// One tool run, recorded without its prompt or its output.
    static func once(
        _ driver: any ToolDriver, _ process: ProcessToolDriver, prompt: String, folder: URL, purpose: ToolPurpose
    ) async -> Run {
        let request = ToolRunRequest(prompt: prompt, folder: folder, purpose: purpose)
        let arguments = process.subprocess(for: request, outputFile: nil).arguments
            .map { $0 == prompt ? "<prompt>" : $0 }
        var record: [String: Any] = [
            "purpose": purpose.rawValue, "arguments": arguments, "exit_status": "not run", "tokens": 0,
        ]
        var text: String?
        var tokens = 0
        let clock = ContinuousClock()
        let started = clock.now
        do {
            let answer = try await driver.run(prompt: prompt, in: folder, purpose: purpose)
            record["exit_status"] = "0"
            tokens = answer.usage.tokens
            record["tokens"] = tokens
            text = answer.text
        } catch let failure as ToolFailure {
            record["exit_status"] = RealProviderRun.exitStatus(failure)
            record["reason"] = failure.description
        } catch {
            record["reason"] = "the run stopped: \(String(describing: type(of: error)))"
        }
        let elapsed = clock.now - started
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        record["seconds"] = (seconds * 100).rounded() / 100
        return Run(record: record, text: text, tokens: tokens)
    }

    static func briefing(_ criteria: [Criterion]) -> Briefing {
        Briefing(
            hash: "harness-facts-check",
            versions: BriefingVersions(roleFileVersion: "0.0.0", contractVersion: 1),
            roleFile: "You build or review what the contract asks, in the folder you are run in.",
            contract: BriefingContract(
                contractVersion: 1, title: "Leverage harness facts check",
                details: "The files in this folder show what this tool can do for Leverage.", criteria: criteria))
    }
}
