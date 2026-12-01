import Foundation
import LeverageKit

/// One contract-draft job: the prompt, one tool run in check mode in a new
/// empty folder, and the contract (RD-37). The tool only writes text: the
/// runner sends the contract, with the task's title and its three stored
/// values as the job's material gave them.
struct DraftJob: Sendable {
    let context: FlowContext

    /// Runs the job `claim` carries; the tool is ended 10 seconds before
    /// `claim.runDueAt` (RD-34). No contract, no result.
    func run(_ claim: JobClaim, input: ContractDraftJobInput) async throws -> JobRunEnd {
        guard let limit = CheckJob.timeLimit(runDueAt: claim.runDueAt, now: context.timing.now()),
              limit >= CheckJob.minimumRunSeconds else {
            context.log.info("job \(claim.jobID.contractString): no time left for a tool run")
            return .noResult
        }
        let nonce = JobPrompts.makeNonce()
        let prompt = JobPrompts.draft(material: input.material, nonce: nonce)
        let ran = try await JobToolRun.run(prompt, job: claim.jobID, timeLimit: limit, context: context)
        // With no draft, no result carries what the run paid for, so it goes
        // in report_cost on the task (FR-077); a login's reports as before.
        func reportUnsent(_ paid: RunSpent, ceilingReached: Bool = false) async throws {
            try await JobToolRun.reportUnsent(
                paid, ceilingReached: ceilingReached, taskID: input.taskID, job: claim.jobID, context: context)
        }
        switch ran.result {
        case .answered(let answer):
            let paid = ran.failedSpent.adding(RunSpent(tokens: answer.usage.tokens, spend: answer.spend))
            guard let contract = DraftParser.parse(answer.text, nonce: nonce, material: input.material) else {
                context.state.toolFailed()
                context.log.warning("job \(claim.jobID.contractString): no draft")
                try await reportUnsent(paid)
                return .noResult
            }
            context.state.toolAnswered()
            return .result(JobResultRequest(result: .contractDraft(contract), tokens: paid.tokens, spend: paid.spend))
        case .failed(let failure):
            context.state.toolFailed()
            context.log.warning("job \(claim.jobID.contractString): \(failure)")
            try await reportUnsent(ran.failedSpent, ceilingReached: failure.isSpendCeiling)
            return .noResult
        case .accountStopped(let report):
            try await reportUnsent(ran.failedSpent)
            return .accountStopped(report)
        }
    }
}
