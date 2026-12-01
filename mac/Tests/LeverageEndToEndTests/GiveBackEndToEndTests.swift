import Foundation
import LeverageKit
import Testing

@Suite("A task given back", .enabled(if: ruleChecksEnabled))
struct GiveBackEndToEndTests {
    @Test("neither builder can claim again after both give the task back and before the owner edits it")
    func testGiveBackWaitsForOwner() async throws {
        try await withRuleChecksWorld("give-back") { world in
            let studio = try await world.addLogin(.gemini, name: "Studio")
            let orchestrator = try await world.owner.connect("Orchestrator", role: .orchestrator, login: studio)
            try await world.owner.waitUntilRunning([orchestrator])

            // Stand-in builders use the real HTTP protocol. Sending the claims and
            // releases one at a time tests refusals without racing two poll loops.
            let onePrompt = try await world.owner.connectByPrompt("First builder", role: .builder, provider: .claude)
            let twoPrompt = try await world.owner.connectByPrompt("Second builder", role: .builder, provider: .codex)
            try world.folder.record(secrets: [onePrompt.seatToken, twoPrompt.seatToken])
            let one = AgentClient(baseURL: EndToEnd.apiURL, seatToken: onePrompt.seatToken)
            let two = AgentClient(baseURL: EndToEnd.apiURL, seatToken: twoPrompt.seatToken)
            #expect(try await one.next(wait: 0).kind == .none)
            #expect(try await two.next(wait: 0).kind == .none)

            let title = "Give back \(world.markers[0])"
            let task = try await world.addTask(title: title).task
            _ = try await world.waitFor("the first contract to enter Ready", task: task) {
                $0.taskID == task && $0.type == .taskReady
            }

            let first = try #require(try await one.claimNextTask(key: IdempotencyKey()).completedResult())
            try #require(first.task.id == task && first.lease.seatID == onePrompt.seatID)
            _ = try await one.releaseTask(taskID: task, reason: .unableToContinue, key: IdempotencyKey()).completedResult()

            let refused = try await one.claimNextTask(key: IdempotencyKey())
            try #require(refused.refusal?.code == .notEligible, "the first builder reclaimed the task it gave back")
            #expect(try await one.next(wait: 0).kind == .none)
            #expect(try await world.owner.listInbox(afterSeq: nil, wait: nil).items.allSatisfy {
                $0.aboutID != task || $0.kind != .refusedForEveryAgent || $0.state != .open
            })

            #expect(try await two.next(wait: 0).kind == .task)
            let second = try #require(try await two.claimNextTask(key: IdempotencyKey()).completedResult())
            try #require(second.task.id == task && second.lease.seatID == twoPrompt.seatID)
            _ = try await two.releaseTask(taskID: task, reason: .unableToContinue, key: IdempotencyKey()).completedResult()

            let opened = try await world.waitFor("Needs you for the task both builders gave back", task: task) {
                $0.taskID == task && $0.type == .inboxOpened && $0.string("kind") == "refused_for_every_agent"
            }
            let items = try await world.owner.listInbox(afterSeq: nil, wait: nil).items.filter {
                $0.aboutID == task && $0.kind == .refusedForEveryAgent && $0.state == .open
            }
            #expect(items.map(\.id) == [try #require(opened.subjectID)])
            for agent in [one, two] {
                #expect(try await agent.next(wait: 0).kind == .none)
                #expect(try await agent.claimNextTask(key: IdempotencyKey()).refusal?.code == .notEligible)
            }

            let editKey = IdempotencyKey()
            let edited = CompleteContractRequest(
                title: title, details: "The revised contract names \(world.markers[1]).",
                criteria: [CriterionInput(text: "criterion-1.txt exists."),
                           CriterionInput(text: "An independent reviewer agrees.", kind: .review)],
                workReference: world.work.path)
            _ = try await world.owner.editContract(taskID: task, edited, key: editKey).completedResult()
            _ = try await world.waitFor("Needs you to close after the owner edits the contract", task: task) {
                $0.type == .inboxResolved && $0.subjectID == opened.subjectID
            }
            let readyKey = IdempotencyKey()
            let ready = try await world.owner.completeContract(taskID: task, edited, key: readyKey)
            try #require(ready.outcome == .pending || ready.outcome == .completed)
            _ = try await world.waitFor("the revised contract to enter Ready", task: task) {
                $0.taskID == task && $0.type == .taskReady && $0.commandID == readyKey.value
            }
            #expect(try await one.next(wait: 0).kind == .task)
            let retry = try #require(try await one.claimNextTask(key: IdempotencyKey()).completedResult())
            #expect(retry.task.id == task && retry.lease.seatID == onePrompt.seatID)

            let events = try await world.owner.task(id: task).events
            let edit = try #require(events.first { $0.type == .taskContractChanged && $0.commandID == editKey.value })
            #expect(events.filter { $0.type == .taskClaimed && $0.seq < edit.seq }.map(\.actorID) == [
                onePrompt.seatID, twoPrompt.seatID,
            ])
            #expect(events.filter { $0.type == .taskReleased && $0.string("reason") == "unable_to_continue" }
                .map(\.actorID) == [onePrompt.seatID, twoPrompt.seatID])
            try checkKeysAndCauses(await world.wholeLog())
            try await world.stopSeats([orchestrator])
        }
    }
}
