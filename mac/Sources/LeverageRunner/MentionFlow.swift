import Foundation
import LeverageKit

/// Answers one independently billed attempt. It has no access to the seat's held work.
struct MentionFlow: Sendable {
    let context: FlowContext
    let driver: any IsolatedToolDriver

    func run(_ mentionID: UUID) async throws -> Bool {
        let api = context.api
        guard case .completed(let attempt?) = try await context.command("start_mention", {
            try await api.startMention(mentionID: mentionID, key: $0)
        }) else { return false }

        let prepared: Prepared?
        do {
            prepared = try await prepare(mentionID: mentionID, attempt: attempt)
        } catch is CancellationError {
            await reportCostOnStop(.none, mentionID: mentionID, attemptID: attempt.attemptID)
            throw CancellationError()
        }
        guard let prepared else {
            try await reportCost(.none, mentionID: mentionID, attemptID: attempt.attemptID)
            try await fail(mentionID: mentionID, attempt: attempt)
            return true
        }
        let run: ToolRun
        do {
            defer { try? FileManager.default.removeItem(at: prepared.request.folder) }
            run = try await driver.executeIsolated(prepared.request)
        } catch is CancellationError {
            await reportCostOnStop(.none, mentionID: mentionID, attemptID: attempt.attemptID)
            throw CancellationError()
        }

        let paid = driver.spent(by: run)
        let ceiling = if case .failed(let failure, _) = run { failure.isSpendCeiling } else { false }
        do {
            try Task.checkCancellation()
            try await reportCost(paid, mentionID: mentionID, attemptID: attempt.attemptID, ceiling: ceiling)
        } catch is CancellationError {
            await reportCostOnStop(paid, mentionID: mentionID, attemptID: attempt.attemptID, ceiling: ceiling)
            throw CancellationError()
        }

        switch run {
        case .failed(_, let evidence):
            if let evidence {
                let now = context.timing.now()
                // Check only the invocation's record. A sign-in probe would run the harness again.
                if case .accountStopped(let outcome) = await context.interruption.decide(after: evidence, at: now,
                                                                                         probeSignIn: false) {
                    // The helper's report against this attempt ends it as interrupted.
                    context.state.accountStopped(Interruption.report(outcome, of: .mentionAttempt(attempt.attemptID), at: now))
                    return true
                }
            }
            try await fail(mentionID: mentionID, attempt: attempt)
        case .answered(let answer):
            if !(try await deliver(answer.text, for: mentionID, prepared: prepared)) {
                try await fail(mentionID: mentionID, attempt: attempt)
            }
        }
        return true
    }

    private struct Prepared {
        let request: ToolRunRequest
        let material: MentionMaterial
        let nonce: String
        var wantsTask: Bool { material.taskRequest != nil }
    }

    private func prepare(mentionID: UUID, attempt: MentionStartResult) async throws -> Prepared? {
        let api = context.api
        guard case .value(let material) = try await context.read("get_mention", {
            try await api.mention(mentionID: mentionID, attemptID: attempt.attemptID)
        }), material.attemptID == attempt.attemptID else { return nil }

        // The selected project and all text are confined to the server's material for this attempt.
        // Refuse a response containing fields reserved for a broader kind of material.
        switch material.kind {
        case .chat:
            guard material.previous != nil, material.material == nil,
                  material.taskRequest == nil || material.requestedTaskID == nil else { return nil }
        case .task:
            guard material.previous == nil, material.material != nil, material.taskRequest == nil,
                  material.requestedTaskID == nil else { return nil }
        case .agent:
            guard material.previous == nil, material.material == nil, material.taskRequest == nil,
                  material.requestedTaskID == nil else { return nil }
        }

        let nonce = JobPrompts.makeNonce()
        let prompt = try MentionPrompt.render(material, wantsTask: material.taskRequest != nil, nonce: nonce)
        guard ProcessToolDriver.tooLong(prompt) == nil,
              let seconds = CheckJob.timeLimit(runDueAt: attempt.endsAt, now: context.timing.now()),
              let folder = WorkFolder.makeIsolatedFolder("mention", root: context.isolatedRoot) else { return nil }
        let request = ToolRunRequest(prompt: prompt, folder: folder, purpose: .check,
                                     timeLimitSeconds: seconds, seatModel: true)
        return Prepared(request: request, material: material, nonce: nonce)
    }

    /// False when the answer holds nothing the runner can post, or its task
    /// request or reply was refused or could not be sent. A refused task
    /// request still posts the reply. A send that landed after all has closed
    /// the attempt, so the server refuses the failure that follows.
    private func deliver(_ text: String, for mentionID: UUID, prepared: Prepared) async throws -> Bool {
        guard let output = MentionPrompt.parse(text, nonce: prepared.nonce, material: prepared.material,
                                               wantsTask: prepared.wantsTask) else { return false }
        let api = context.api
        let attemptID = prepared.material.attemptID
        let taskID: UUID?
        if let proposal = output.proposal {
            let request = CreateTaskRequest(title: proposal.title, details: proposal.details, criteria: proposal.criteria,
                                            mentionID: mentionID)
            // The server applies the requested project and consumes the request once.
            // Transport retries keep this attempt's key. Ask again starts a fresh attempt.
            let creation = try await context.command("create_task", key: key("task", id: attemptID)) {
                try await api.createTask(request, key: $0)
            }
            switch creation {
            case .completed(let created?): taskID = created.taskID
            case .refused: taskID = nil
            case .failed, .completed(nil): return false
            }
        } else {
            // The server's receipt identifies a created task even while its contract is checked.
            taskID = prepared.material.requestedTaskID
        }
        let reply = MentionReplyRequest(attemptID: attemptID, text: output.text, mentions: output.mentions ?? [],
                                        newTaskID: taskID)
        let sent = try await context.command("reply_to_mention", key: key("reply", id: attemptID)) {
            try await api.replyToMention(mentionID: mentionID, reply, key: $0)
        }
        if case .completed = sent { return true }
        return false
    }

    /// Ends the open attempt at once (FR-128), so the owner sees Ask again
    /// instead of the reply line until the deadline. A report the server
    /// refuses, or still cannot take by the attempt's deadline, leaves the
    /// attempt to that deadline. It is not a failed tool run and never stops
    /// the seat.
    private func fail(mentionID: UUID, attempt: MentionStartResult) async throws {
        let api = context.api
        let request = MentionFailRequest(attemptID: attempt.attemptID)
        _ = try await context.command("fail_mention", key: key("fail", id: attempt.attemptID),
                                      giveUpAt: attempt.endsAt) {
            try await api.failMention(mentionID: mentionID, request, key: $0)
        }
    }

    private func reportCost(_ paid: RunSpent, mentionID: UUID, attemptID: UUID, ceiling: Bool = false) async throws {
        let api = context.api
        let request = MentionCostRequest(attemptID: attemptID, tokens: paid.tokens, spend: paid.spend,
                                         runCeilingReached: ceiling)
        _ = try await context.command("report_mention_cost", key: key("cost", id: attemptID)) {
            try await api.reportMentionCost(mentionID: mentionID, request, key: $0)
        }
    }

    /// Stopping a child can still leave completed provider requests. Try the same
    /// key inside the runner's stop grace, where cancellation of the child cannot cancel the send.
    private func reportCostOnStop(_ paid: RunSpent, mentionID: UUID, attemptID: UUID, ceiling: Bool = false) async {
        await Task.detached {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { try? await reportCost(paid, mentionID: mentionID, attemptID: attemptID, ceiling: ceiling) }
                group.addTask { try? await Task.sleep(for: .seconds(2)) }
                await group.next()
                group.cancelAll()
            }
        }.value
    }

    private func key(_ operation: String, id: UUID) -> IdempotencyKey {
        IdempotencyKey("mention-\(operation)-\(id.contractString)")!
    }
}
