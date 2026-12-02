import Foundation
import LeverageKit

/// The builder waits inside the flow so that its lease heartbeat keeps running.
struct BuilderQuestions: Sendable {
    let context: FlowContext
    let taskID: UUID

    var releaseReason: ReleaseReason = .unableToContinue

    private func giveBack() async throws -> BuilderFlow.Step {
        if releaseReason == .blocked { return try await context.releaseBlocked(taskID) }
        return .end(try await context.releaseBuilderTask(taskID))
    }

    enum Result {
        case ready(BriefingResponse)
        case step(BuilderFlow.Step)
    }

    func ask(_ reason: String, solutions: [QuestionSolution], about target: String, questionID: inout UUID?) async throws -> BuilderFlow.Step? {
        let text = FramedOutput.limited(reason.replacingOccurrences(of: "\0", with: ""), to: 4000)
        let request = AskQuestionRequest(
            text: text.isEmpty ? "What does the builder need to continue?" : text,
            assumption: "", blocking: true, solutions: solutions)
        // The server finds the question for this target in the lease's event log
        // if a fresh runner later continues the task on another credential.
        let key = IdempotencyKey("runner-question-\(target)-\(UUID().contractString)")!
        let api = context.api
        let sent = try await context.command("ask_question", key: key) {
            try await api.askQuestion(taskID: taskID, request, key: $0)
        }
        if let step = try await context.builderStep(sent, taskID: taskID) { return step }
        guard case .completed(let asked?) = sent else {
            return try await giveBack()
        }
        questionID = asked.questionID
        context.log.info("task \(taskID.contractString): asked question \(asked.questionID.contractString)")
        return nil
    }

    func requestAccess(_ description: String, key: IdempotencyKey = IdempotencyKey()) async throws -> BuilderFlow.Step {
        let trimmed = description.replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try await giveBack() }
        let request = RequestAccessRequest(description: String(trimmed.unicodeScalars.prefix(2000)), solutions: BuilderSolutionCopy.access)
        let api = context.api
        let sent = try await context.command("request_access", key: key) { key in
            try await api.requestAccess(taskID: taskID, request, key: key)
        }
        if let step = try await context.builderStep(sent, taskID: taskID) { return step }
        return .end(.paused)
    }

    func wait(for questionID: UUID, briefingHash: String) async throws -> Result {
        let api = context.api
        var current: BriefingResponse?
        while true {
            try Task.checkCancellation()
            switch try await context.read("get_question", {
                try await api.getQuestion(taskID: taskID, questionID: questionID)
            }) {
            case .value(let question):
                if question.outcome == .overturned {
                    return .step(try await giveBack())
                }
                if question.outcome == .answered, let answer = question.answer, let basis = question.basis {
                    if let current {
                        if current.briefing.answers.contains(AnsweredQuestion(
                            text: question.text, answer: answer, basis: basis)) {
                            return .ready(current)
                        }
                    } else {
                        switch try await context.read("get_task_briefing", { try await api.taskBriefing(taskID: taskID) }) {
                        case .value(let response):
                            if response.briefing.hash != briefingHash { return .step(.restart(acknowledge: true)) }
                            current = response
                            // Recheck this question in case it was overturned while
                            // reading the briefing, which may include other answers.
                            continue
                        case .refused(let code):
                            return .step(try await context.builderStep(refused: code, taskID: taskID))
                        case .gone: return .step(.end(.ended))
                        case .failed: return .step(try await giveBack())
                        }
                    }
                }
            case .refused(let code):
                return .step(try await context.builderStep(refused: code, taskID: taskID))
            case .gone: return .step(.end(.ended))
            case .failed: return .step(try await giveBack())
            }
            current = nil
            // Keep the seat polling. Resume and a changed briefing can precede
            // the answer in /next, so read the known question after any result.
            try await Task.sleep(for: context.timing.idlePause)
            switch try await context.read("get_next", { try await api.next(wait: context.timing.nextWait) }) {
            case .value: continue
            case .refused(let code):
                return .step(try await context.builderStep(refused: code, taskID: taskID))
            case .gone: return .step(.end(.ended))
            case .failed: return .step(try await giveBack())
            }
        }
    }
}
