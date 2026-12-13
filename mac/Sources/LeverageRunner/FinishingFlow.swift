import Foundation
import LeverageKit

/// What a builder does after its task's outward actions are approved.
struct FinishingFlow: Sendable {
    let context: FlowContext

    func continueTask(_ taskID: UUID, acknowledgement: Acknowledgement = .always) async throws -> FlowEnd {
        // The owner can return the work between the poll and the briefing
        // read. The fresh briefing decides which work the lease is for.
        try await BuilderFlow(context: context).continueTask(taskID, acknowledgement: acknowledgement)
    }

    /// A resume, a changed briefing or a helper's continuation names only
    /// the task. Approved and started actions belong to Finishing.
    static func hasApprovedWork(_ briefing: Briefing) -> Bool {
        briefing.contract.actions.contains { $0.state == .approved || $0.state == .started }
    }

    func perform(_ taskID: UUID, _ response: BriefingResponse, acknowledge: Bool) async throws -> BuilderFlow.Step {
        let api = context.api
        let briefing = response.briefing
        if acknowledge, let step = try await context.builderStep(context.command("acknowledge_task_briefing", {
            try await api.acknowledgeTaskBriefing(taskID: taskID, briefingHash: briefing.hash, key: $0)
        }), taskID: taskID) { return step }

        let actions = briefing.contract.actions
        // Once any action was started, only the owner can settle what
        // happened. The runner must not repeat it or start another action.
        guard !actions.contains(where: { $0.state == .started }) else {
            return .end(try await context.releaseBuilderTask(taskID))
        }
        let approved = actions.filter { $0.state == .approved }.sorted { $0.position < $1.position }
        guard !approved.isEmpty else { return .end(.finished) }
        guard let folder = WorkFolder.reviewer(reference: response.workReference, places: context.places) else {
            return .end(try await context.releaseBuilderTask(taskID))
        }

        for action in approved {
            if let step = try await perform(action, taskID: taskID, briefing: briefing, folder: folder) {
                return step
            }
        }
        return .end(.finished)
    }

    private func perform(_ action: Action, taskID: UUID, briefing: Briefing, folder: URL) async throws
        -> BuilderFlow.Step? {
        let api = context.api
        try Task.checkCancellation()
        let evidence: OutwardAction.StartEvidence?
        let observation: String?
        if let condition = action.condition {
            guard action.taskID == taskID else { return .end(try await context.releaseBuilderTask(taskID)) }
            switch try await check(condition, for: action, in: briefing, folder: folder) {
            case .step(let step): return step
            case .ready(let proof, let sendEvidence):
                observation = proof
                evidence = sendEvidence ? .init(kind: .note, value: proof) : nil
            }
        } else {
            evidence = nil
            observation = nil
        }
        try Task.checkCancellation()
        if let step = try await context.builderStep(context.command("start_action", {
            if let evidence {
                return try await api.startAction(taskID: taskID, actionID: action.id, evidence: evidence, key: $0)
            }
            return try await api.startAction(taskID: taskID, actionID: action.id, key: $0)
        }), taskID: taskID) { return step }

        let nonce = JobPrompts.makeNonce()
        let prompt = Prompts.action(contract: briefing.contract, action: action, nonce: nonce, observation: observation)
        // A possibly completed outward action must never be attempted
        // again, including on the build flow's short rate-limit path.
        // An outward action is no build run: subagents are not allowed in it (FR-219).
        switch try await context.runBuilderTool(
            taskID: taskID, prompt: prompt, folder: folder, retryInPlace: false, subagents: false) {
        case .step(let step):
            return step
        case .tool(.accountStopped(let report)):
            return .end(.accountStopped(report))
        case .tool(.failed):
            context.state.toolFailed()
        case .tool(.answered(let answer)):
            switch ActionResultParser.parse(answer.text, nonce: nonce) {
            case .done:
                context.state.toolAnswered()
                try Task.checkCancellation()
                // The last action done ends the task: what the run recorded
                // goes first, while the seat still holds it.
                await context.transcript(for: taskID).flush()
                return try await context.builderStep(context.command("report_action_done", {
                    try await api.reportActionDone(taskID: taskID, actionID: action.id, key: $0)
                }), taskID: taskID)
            case .cannot:
                context.state.toolAnswered()
            case nil:
                context.state.toolFailed()
            }
        }
        return .end(try await context.releaseBuilderTask(taskID))
    }

    /// The server controls whether start_action takes evidence. An existing
    /// condition still deserves a check after the setting is turned off.
    private enum ConditionResult {
        case ready(String, sendEvidence: Bool)
        case step(BuilderFlow.Step)
    }

    private func check(_ condition: String, for action: Action, in briefing: Briefing, folder: URL) async throws
        -> ConditionResult {
        let taskID = action.taskID
        let api = context.api
        let target = action.id.contractString
        let questions = BuilderQuestions(context: context, taskID: taskID)
        var questionID = briefing.builderQuestions[target]
        var current = briefing
        while true {
            if let questionID {
                switch try await questions.wait(for: questionID, briefingHash: briefing.hash) {
                case .step(let step): return .step(step)
                case .ready(let read): current = read.briefing
                }
            }
            let canInspect = ProviderTables.generated.canReview(context.interruption.provider)
            if canInspect {
                let sendEvidence: Bool
                switch try await context.read("get_join", { try await api.join() }) {
                case .value(let join): sendEvidence = join.agentActionsEnabled == true
                case .refused(let code): return .step(try await context.builderStep(refused: code, taskID: taskID))
                case .gone, .failed: return .step(.end(try await context.releaseBuilderTask(taskID)))
                }
                let nonce = JobPrompts.makeNonce()
                let prompt = Prompts.actionCheck(action, condition: condition, briefing: current, nonce: nonce)
                switch try await context.runBuilderTool(
                    taskID: taskID, prompt: prompt, folder: folder, retryInPlace: false, subagents: false, purpose: .inspect) {
                case .step(let step): return .step(step)
                case .tool(.accountStopped(let report)): return .step(.end(.accountStopped(report)))
                case .tool(.failed): context.state.toolFailed()
                case .tool(.answered(let answer)):
                    let output = FramedOutput(answer.text, nonce: nonce)
                    let verdicts = output.fields(JobPrompts.verdictMarker(nonce))
                    context.state.toolAnswered()
                    if output.lines.filter({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }).count == 2,
                       verdicts.count == 1, verdicts[0].value == "PASSED",
                       let reason = output.fields(JobPrompts.reasonMarker(nonce)).first,
                       reason.line > verdicts[0].line,
                       let proof = output.recommendationReason(nonce: nonce), !proof.hasPrefix("<"),
                       !proof.contains("://"),
                       context.redaction.redactOutbound(proof, maxScalars: 500) == proof {
                        return .ready(proof, sendEvidence: sendEvidence)
                    }
                }
            }
            // One blocking question per action in this lease. An answer
            // supplies context for another check, never permission to skip it.
            guard questionID == nil else { return .step(.end(try await context.releaseBuilderTask(taskID))) }
            let problem = canInspect ? "I could not verify this action’s condition" : "This tool cannot inspect the condition in review mode"
            let reason = context.redaction.redactOutbound(
                "\(problem): \(condition) What should I check?", maxScalars: 4000)
            if let step = try await questions.ask(reason, solutions: BuilderSolutionCopy.question, about: target, questionID: &questionID) {
                return .step(step)
            }
        }
    }
}
