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
                    context.state.accountStopped(Interruption.report(outcome, of: .mentionAttempt(attempt.attemptID), at: now))
                }
            }
        case .answered(let answer):
            try await deliver(answer.text, for: mentionID, prepared: prepared)
        }
        return true
    }

    private struct Prepared {
        let request: ToolRunRequest
        let material: MentionMaterial
        let nonce: String
        let createKey: IdempotencyKey
        let priorTaskID: UUID?
        var wantsTask: Bool { material.taskRequest != nil && priorTaskID == nil }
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
            guard material.previous != nil, material.material == nil else { return nil }
        case .task:
            guard material.previous == nil, material.material != nil, material.taskRequest == nil else { return nil }
        case .agent:
            guard material.previous == nil, material.material == nil, material.taskRequest == nil else { return nil }
        }

        let createKey = key("task", id: mentionID)
        var priorTaskID: UUID?
        if material.kind == .chat {
            guard case .value(let previous) = try await recoverTask(key: createKey, endsAt: attempt.endsAt) else {
                return nil
            }
            priorTaskID = previous
        }
        let nonce = JobPrompts.makeNonce()
        let prompt = try MentionPrompt.render(material, wantsTask: material.taskRequest != nil && priorTaskID == nil,
                                              nonce: nonce)
        guard ProcessToolDriver.tooLong(prompt) == nil,
              let seconds = CheckJob.timeLimit(runDueAt: attempt.endsAt, now: context.timing.now()),
              let folder = try? Self.makeFolder() else { return nil }
        let request = ToolRunRequest(prompt: prompt, folder: folder, purpose: .check,
                                     timeLimitSeconds: seconds, seatModel: true)
        return Prepared(request: request, material: material, nonce: nonce, createKey: createKey, priorTaskID: priorTaskID)
    }

    private static func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("leverage-mention-\(UUID().contractString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    /// The create receipt survives the attempt. A rearmed reply links it even if Create tasks changed since.
    private func recoverTask(key: IdempotencyKey, endsAt: Date) async throws -> Read<UUID?> {
        let api = context.api
        while context.timing.now() < endsAt {
            switch try await context.read("get_command", { try await api.command(key: key) }) {
            case .gone: return .value(nil)
            case .value(let outcome) where outcome.command == .addTask && outcome.outcome == .completed:
                guard let task = outcome.result?["task_id"]?.stringValue.flatMap(UUID.init(uuidString:)) else {
                    return .failed
                }
                return .value(task)
            case .value(let outcome) where outcome.command == .addTask && outcome.outcome == .pending:
                try await Task.sleep(for: context.timing.errorPause)
            default: return .failed
            }
        }
        return .failed
    }

    private func deliver(_ text: String, for mentionID: UUID, prepared: Prepared) async throws {
        guard let output = MentionPrompt.parse(text, nonce: prepared.nonce, material: prepared.material,
                                               wantsTask: prepared.wantsTask) else { return }
        let api = context.api
        let taskID: UUID?
        if let proposal = output.proposal {
            let request = CreateTaskRequest(title: proposal.title, details: proposal.details, criteria: proposal.criteria,
                                            mentionID: mentionID)
            // The server applies the project the owner selected, including no project.
            guard case .completed(let created?) = try await context.command("create_task", key: prepared.createKey, {
                try await api.createTask(request, key: $0)
            }) else { return }
            taskID = created.taskID
        } else {
            taskID = prepared.priorTaskID
        }
        let attemptID = prepared.material.attemptID
        let reply = MentionReplyRequest(attemptID: attemptID, text: output.text, mentions: output.mentions ?? [],
                                        newTaskID: taskID)
        _ = try await context.command("reply_to_mention", key: key("reply", id: attemptID)) {
            try await api.replyToMention(mentionID: mentionID, reply, key: $0)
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
