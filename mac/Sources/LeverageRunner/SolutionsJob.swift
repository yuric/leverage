import Foundation
import LeverageKit

/// One advisory run for the claimed revision. The submitted result has no choice command.
struct SolutionsJob {
    let context: FlowContext
    let driver: any IsolatedToolDriver

    func run(_ claim: JobClaim, input: ProposeSolutionsJobInput) async throws -> JobRunEnd {
        let now = context.timing.now()
        guard let limit = CheckJob.timeLimit(runDueAt: claim.runDueAt, now: now), limit >= CheckJob.minimumRunSeconds,
              input.material.choices.contains(where: { $0.choice != .other }) else { return .noResult }
        let nonce = JobPrompts.makeNonce()
        let prompt = JobPrompts.solutions(material: input.material, nonce: nonce)
        guard JobToolRun.tooLong(prompt) == nil, reserveAttempt(claim.jobID) else { return .noResult }

        let ran = try await JobToolRun.run(prompt, job: claim.jobID, timeLimit: limit, context: context, isolatedDriver: driver)
        var paid = ran.failedSpent
        var ceiling = false
        var end = JobRunEnd.noResult
        // An isolated run neither counts toward nor clears the three failed
        // tool runs that stop the seat: a best-effort invocation that answers
        // nothing readable (Grok's never-run plan mode, say) fails only this
        // job, which gets no result, and leaves the seat's other work
        // running, as a failed mention reply does (FR-131, FR-139).
        switch ran.result {
        case .answered(let answer):
            paid = paid.adding(RunSpent(tokens: answer.usage.tokens, spend: answer.spend))
            if let result = Self.parse(answer.text, material: input.material, nonce: nonce) {
                return .result(JobResultRequest(result: .proposeSolutions(result), tokens: paid.tokens, spend: paid.spend))
            }
            context.log.warning("job \(claim.jobID.contractString): the recommendation was unreadable")
        case .failed(let failure):
            ceiling = failure.isSpendCeiling
        case .accountStopped(let report):
            end = .accountStopped(report)
        }
        try await JobToolRun.reportUnsent(paid, ceilingReached: ceiling, taskID: input.taskID,
                                          job: claim.jobID, context: context, bindToJob: true)
        return end
    }

    /// claim-next can return this job after a restart with a different deadline if the
    /// owner changed the workspace timeout. Reserve its immutable ID before invoking the tool.
    private func reserveAttempt(_ jobID: UUID) -> Bool {
        let marker = Self.marker(jobID, support: context.supportFolder)
        do {
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data().write(to: marker, options: .withoutOverwriting)
            return true
        } catch {
            return false
        }
    }

    /// A successful submission ends the job. For a run without a result, keep the empty ID
    /// marker so even changing the server timeout cannot pay for another invocation.
    static func forgetCompleted(_ jobID: UUID, support: String) {
        try? FileManager.default.removeItem(at: marker(jobID, support: support))
    }

    private static func marker(_ jobID: UUID, support: String) -> URL {
        URL(fileURLWithPath: support, isDirectory: true).appendingPathComponent("solution-attempts", isDirectory: true)
            .appendingPathComponent(jobID.contractString)
    }

    static func parse(_ text: String, material: ProposeSolutionsJobInput.Material, nonce: String) -> ProposeSolutionsJobResult? {
        let frame = FramedOutput(text, nonce: nonce)
        let choices = frame.fields(JobPrompts.recommendMarker(nonce))
        let values = frame.fields(JobPrompts.valueMarker(nonce))
        guard choices.count == 1, values.count <= 1, let reason = frame.recommendationReason(nonce: nonce),
              let choice = InboxChoice(rawValue: choices[0].value),
              choice != .other, material.choices.contains(where: { $0.choice == choice }) else { return nil }
        var suggested: [String: JSONValue]?
        if let value = values.first?.value {
            switch choice {
            case .raiseCap:
                // Validate the decimal spelling before conversion. Rounding a Double first can
                // turn a negative underflow into zero or an over-limit fraction into the maximum.
                guard value.wholeMatch(of: /(?:0|[1-9][0-9]{0,7})(?:\.[0-9]{1,6})?/) != nil,
                      let amount = Double(value) else { return nil }
                suggested = ["budget_cap": .number(amount)]
            case .overrideOnce:
                guard !value.isEmpty else { return nil }
                suggested = ["reason": .string(value)]
            default:
                return nil
            }
        }
        return ProposeSolutionsJobResult(recommendedChoice: choice, reason: reason, suggestedValue: suggested)
    }
}
