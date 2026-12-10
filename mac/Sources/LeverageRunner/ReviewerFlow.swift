import Foundation
import LeverageKit

/// A reviewer's work on one review: claim it, acknowledge its briefing,
/// drive the tool once, read-only, in the work folder, and give the
/// verdict: passed, or failed naming the builder criteria the tool failed,
/// with the tool's tokens and spend (0 for a login, CL-6, CL-11). A pass that
/// answers `pending` (a model check at "when the review has passed",
/// milestone 4) is waited on by its key, with the heartbeat running; once it
/// is decided, a pass or a failed review alike, the flow ends.
struct ReviewerFlow: Sendable {
    let context: FlowContext
    /// General can run on Gemini, which cannot drive the review prompt (GA-9).
    let canRunReview: Bool

    /// Claims the next review and does it; nil when nothing was claimed.
    func claim() async throws -> FlowEnd? {
        guard canRunReview else { return nil }
        let api = context.api
        guard case .completed(let claim?) = try await context.command("claim_next_review", {
            try await api.claimNextReview(key: $0)
        }) else { return nil }
        context.log.info("claimed review \(claim.review.id.contractString)")
        // The review start's result says whether the subagents switch is on (FR-219).
        context.subagentSwitch.record(claim.subagentsEnabled, for: claim.review.id)
        let start = BriefingResponse(briefing: claim.briefing, workReference: claim.workReference)
        return try await work(claim.review.id, start: start, leaseDue: claim.lease.leaseDueAt)
    }

    /// Goes on with a review this seat holds, from its briefing: on
    /// `briefing_changed` acknowledging it first, and at the start of a run
    /// that continues the review only when asked (HD-9).
    func continueReview(_ reviewID: UUID, acknowledgement: Acknowledgement = .always) async throws -> FlowEnd {
        try await work(reviewID, start: nil, leaseDue: nil, acknowledgement: acknowledgement)
    }

    private func work(
        _ reviewID: UUID, start: BriefingResponse?, leaseDue: Date?, acknowledgement: Acknowledgement = .always
    ) async throws -> FlowEnd {
        context.state.hold(.review(reviewID))
        let end: FlowEnd
        if canRunReview {
            end = try await Heartbeat.around(.review(reviewID), leaseDue: leaseDue, context: context) {
                try await steps(reviewID, start: start, acknowledgement: acknowledgement)
            }
        } else {
            end = try await release(reviewID)
        }
        if end != .paused {
            context.state.hold(.nothing)
            context.subagentSwitch.forget(reviewID)
        }
        if case .accountStopped(let report) = end { context.state.accountStopped(report) }
        context.state.flowEnded(end, of: .review(reviewID))
        context.log.info("review \(reviewID.contractString): \(end.name)")
        return end
    }

    private enum Step {
        case end(FlowEnd)
        /// Read the briefing again; `acknowledge` when the refusal asked for
        /// an acknowledgement.
        case restart(acknowledge: Bool)
    }

    private func steps(_ reviewID: UUID, start: BriefingResponse?, acknowledgement: Acknowledgement) async throws
        -> FlowEnd {
        let api = context.api
        var briefing = start
        var restarts = 0
        var acknowledge = acknowledgement == .always
        while true {
            let current: BriefingResponse
            if let briefing {
                current = briefing
            } else {
                switch try await context.read("get_review_briefing", {
                    try await api.reviewBriefing(reviewID: reviewID)
                }) {
                case .value(let read): current = read
                case .refused(let code):
                    switch try await answer(code, reviewID) {
                    case .end(let end): return end
                    case .restart(let asked):
                        acknowledge = acknowledge || asked
                        restarts += 1
                        if restarts > BuilderFlow.maximumRestarts { return try await release(reviewID) }
                        try await Task.sleep(for: context.timing.errorPause)
                        continue
                    }
                case .gone: return .ended
                case .failed: return try await release(reviewID)
                }
            }
            switch try await attempt(reviewID, current, acknowledge: acknowledge) {
            case .end(let end):
                return end
            case .restart(let asked):
                acknowledge = acknowledge || asked
                restarts += 1
                if restarts > BuilderFlow.maximumRestarts { return try await release(reviewID) }
                briefing = nil
            }
        }
    }

    private func attempt(_ reviewID: UUID, _ response: BriefingResponse, acknowledge: Bool) async throws -> Step {
        let api = context.api
        let taskID = response.briefing.contract.criteria.first?.taskID
        guard let folder = WorkFolder.reviewer(reference: response.workReference, places: context.places,
                                                taskID: taskID, snapshotHash: response.briefing.reviewSnapshotHash) else {
            context.log.warning(
                "review \(reviewID.contractString): its work reference names no folder on this Mac a tool may be run in")
            return .end(try await release(reviewID))
        }
        let hash = response.briefing.hash
        if acknowledge, let step = try await check(context.command("acknowledge_review_briefing", {
            try await api.acknowledgeReviewBriefing(reviewID: reviewID, briefingHash: hash, key: $0)
        }), reviewID) { return step }

        let numbered = Prompts.builderCriteria(of: response.briefing.contract.criteria)
        // While the review start said the subagents switch is on, the
        // prompt says the tool may start subagents where the driver invites
        // them (FR-219, `SubagentPolicy.inviting`).
        let switchOn = context.subagentSwitch.isOn(reviewID)
        let request = SubagentPolicy.inviting(ToolRunRequest(
            prompt: Prompts.reviewer(briefing: response.briefing), folder: folder, purpose: .review,
            subagents: switchOn ? .allowed : .asBefore), driver: context.driver)
        let prompt = request.prompt
        if case .turnedOff(let way, let current) = context.driver.subagentDecision(for: request) {
            context.log.info("review \(reviewID.contractString): \(SubagentPolicy.note(way, current: current))")
        }
        let answer: ToolAnswer
        let driver = context.driver
        // What the failed attempts of a token run paid for (FR-077); a
        // login's pay nothing.
        let paid = SpentTally()
        switch try await context.interruption.run(for: .review(reviewID), {
            let run = try await driver.execute(request)
            if case .failed = run { paid.add(driver.spent(by: run)) }
            return run
        }) {
        case .answered(let answered):
            answer = answered
        case .failed(let failure):
            context.state.toolFailed()
            context.log.warning("review \(reviewID.contractString): \(failure)")
            try await reportUnsent(
                paid.total, ceilingReached: failure.isSpendCeiling, taskID: taskID, review: reviewID)
            return .end(try await release(reviewID))
        case .accountStopped(let report):
            context.log.warning("review \(reviewID.contractString): the account stopped (\(report.kind.rawValue))")
            try await reportUnsent(paid.total, ceilingReached: false, taskID: taskID, review: reviewID)
            return .end(.accountStopped(report))
        }
        let verdict: GiveVerdictRequest
        if numbered.isEmpty {
            guard let whole = AnswerParser.reviewerWholeTask(answer.text) else {
                return .end(try await releaseUnparseable(
                    reviewID: reviewID, taskID: taskID, paid: paid.total, answer: answer,
                    message: "no whole-task verdict"))
            }
            context.state.toolAnswered()
            let reviewCriteria = response.briefing.contract.criteria.filter { $0.kind == .review }.map(\.id)
            let passed = whole.verdict == .pass
            let notes = sanitizedNotes(whole.notes, fallback: passed ? "The task holds." : "The task does not hold.")
            verdict = GiveVerdictRequest(
                verdict: passed ? .passed : .failed, failedCriteria: passed ? [] : reviewCriteria, notes: notes,
                tokens: answer.usage.tokens, spend: answer.spend)
        } else {
            guard let review = AnswerParser.reviewer(answer.text, expecting: numbered.map(\.number)) else {
                return .end(try await releaseUnparseable(
                    reviewID: reviewID, taskID: taskID, paid: paid.total, answer: answer,
                    message: "no verdict for every criterion"))
            }
            context.state.toolAnswered()

            let failed = numbered.filter { review.failed.contains($0.number) }
            let fallback = failed.isEmpty
                ? "Every criterion holds."
                : "Criterion \(failed.map { String($0.number) }.joined(separator: ", ")) does not hold."
            let notes = sanitizedNotes(review.notes, fallback: fallback)
            verdict = GiveVerdictRequest(
                verdict: failed.isEmpty ? .passed : .failed, failedCriteria: failed.map(\.criterion.id), notes: notes,
                tokens: answer.usage.tokens, spend: answer.spend)
        }
        if let step = try await check(context.command("give_verdict", {
            try await api.giveVerdict(reviewID: reviewID, verdict, key: $0)
        }), reviewID) { return step }
        return .end(.finished)
    }

    private func sanitizedNotes(_ raw: String?, fallback: String) -> String {
        guard let raw else { return fallback }
        let cleaned = context.redaction.redactOutbound(raw, maxScalars: AnswerParser.maximumLength)
        return cleaned.isEmpty ? fallback : cleaned
    }

    private func releaseUnparseable(
        reviewID: UUID, taskID: UUID?, paid: RunSpent, answer: ToolAnswer, message: String
    ) async throws -> FlowEnd {
        context.state.toolFailed()
        context.log.warning("review \(reviewID.contractString): \(message)")
        try await reportUnsent(
            paid.adding(RunSpent(tokens: answer.usage.tokens, spend: answer.spend)),
            ceilingReached: false, taskID: taskID, review: reviewID)
        return try await release(reviewID)
    }

    /// Reports, with `report_cost` on the reviewed task, what a review paid
    /// for when it sends no verdict, the one report that would have carried
    /// it (FR-077); with `run_ceiling_reached` after a ceiling stop. Nothing
    /// is sent when nothing was spent, so a login's review behaves as
    /// before. A report that is not accepted never stops the review being
    /// given back, and the log names no token value.
    private func reportUnsent(_ paid: RunSpent, ceilingReached: Bool, taskID: UUID?, review: UUID) async throws {
        guard let taskID, paid.spend > 0 || ceilingReached else { return }
        let api = context.api
        let cost = ReportCostRequest(tokens: paid.tokens, spend: paid.spend, runCeilingReached: ceilingReached)
        switch try await context.command("report_cost", { try await api.reportCost(taskID: taskID, cost, key: $0) }) {
        case .completed: context.log.info("review \(review.contractString): reported the spend of a run with no verdict")
        case .refused, .failed:
            context.log.warning("review \(review.contractString): the spend of a run with no verdict was not accepted")
        }
    }

    private func check<Result>(_ sent: Sent<Result>, _ reviewID: UUID) async throws -> Step? {
        switch sent {
        case .completed: return nil
        case .refused(let code): return try await answer(code, reviewID)
        case .failed: return .end(try await release(reviewID))
        }
    }

    private func answer(_ code: RefusalCode, _ reviewID: UUID) async throws -> Step {
        switch RefusalAction(code) {
        case .restart: return .restart(acknowledge: RefusalAction.asksForAcknowledgement(code))
        case .pause: return .end(.paused)
        case .end: return .end(.ended)
        case .release: return .end(try await release(reviewID))
        }
    }

    /// Gives the review back (release review).
    private func release(_ reviewID: UUID) async throws -> FlowEnd {
        let api = context.api
        _ = try await context.command("release_review") { try await api.releaseReview(reviewID: reviewID, key: $0) }
        return .released
    }
}
