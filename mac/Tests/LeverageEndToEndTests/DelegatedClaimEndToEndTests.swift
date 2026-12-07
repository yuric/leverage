import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

extension LeverageEndToEnd {
    @Suite("A delegated claim")
    struct DelegatedClaimEndToEndTests {
        @Test("only the named agent takes the task and its assignment survives Done")
        func delegatedClaim() async throws {
            let folder = try TestFolder("delegated-claim")
            let tools = try StandIns.copy(into: folder.url)
            let work = try folder.folder("work")
            let owner = try await EndToEnd.owner()
            try await owner.turnShippedRulesOff()
            let helperToken = try #require(try await owner.issueHelperToken(
                name: "Delegated claim Mac", idempotencyKey: IdempotencyKey().value))
            try folder.record(secrets: [EndToEnd.ownerPassword, owner.transport.token ?? "", helperToken,
                                        StandIns.statusEmail, StandIns.statusOrganisation].filter { !$0.isEmpty })
            let follower = try await EventFollower.fromNow(owner: owner)
            let helper = try await RunningHelper(token: helperToken, folder: folder, tools: tools)

            try await withCleanup {
                let claude = try await owner.addLogin(.claude, name: "Delegated claim build login")
                let delegate = try await owner.connect("Named builder", role: .builder, login: claude)
                try await owner.waitUntilRunning([delegate])
                _ = try await owner.pauseSeat(seatID: delegate, key: IdempotencyKey()).completedResult()

                let prompt = try await owner.connectByPrompt("Another builder", role: .builder, provider: .codex)
                try folder.record(secrets: [prompt.seatToken, prompt.text])
                let other = AgentClient(baseURL: owner.transport.baseURL, seatToken: prompt.seatToken)
                _ = try await other.join()

                let title = "Build the delegated example"
                let added = try await owner.addTask(
                    AddTaskRequest(title: title, workReference: work.path, state: .backlog), key: IdempotencyKey())
                let task = try #require(try added.completedResult()?.taskID)
                _ = try await owner.setDelegate(taskID: task, seatID: delegate, key: IdempotencyKey()).completedResult()
                let contract = CompleteContractRequest(title: title, details: "Build the example in its work folder.",
                    criteria: [CriterionInput(text: "criterion-1.txt exists."),
                               CriterionInput(text: "An independent reviewer agrees.", kind: .review)], workReference: work.path)
                _ = try await owner.completeContract(taskID: task, contract, key: IdempotencyKey()).completedResult()

                let board = try await owner.board()
                let card = try #require(board.tasks.first { $0.task.id == task })
                #expect(card.task.delegateSeatID == delegate)
                #expect(card.delegation?.waiting == true)
                #expect(try await other.next(wait: 0).kind == .none)
                let claim = try await other.claimNextTask(key: IdempotencyKey())
                #expect(claim.refusal?.code == .notEligible)
                _ = try await owner.removeSeat(seatID: prompt.seatID, key: IdempotencyKey()).completedResult()
                _ = try await owner.resumeSeat(seatID: delegate, key: IdempotencyKey()).completedResult()

                try await eventually("the named builder submits", deadline: Patience.seconds(120)) {
                    try await owner.task(id: task).task.state == .inReview
                }
                let codex = try await owner.addLogin(.codex, name: "Delegated claim review login")
                let reviewer = try await owner.connect("Delegated claim reviewer", role: .reviewer, login: codex)
                try await owner.waitUntilRunning([reviewer])
                _ = try await follower.wait(for: "the delegated task reaches Done", deadline: Patience.seconds(120)) {
                    $0.taskID == task && $0.type == .taskDone
                }
                let events = await follower.events(of: task)
                try inOrder(events, [
                    .type(.taskDelegated),
                    .type(.taskClaimed) { $0.actorID == delegate },
                    .type(.criterionPassed) { $0.actorID == delegate },
                    .type(.taskSubmitted) { $0.actorID == delegate },
                    .type(.reviewPassed) { $0.actorID == reviewer },
                    .type(.taskDone),
                ])
                #expect(events.filter { $0.type == .taskClaimed }.map(\.actorID) == [delegate])
                #expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("criterion-1.txt").path))

                try await owner.stopAndWait(seat: reviewer)
                try await owner.stopAndWait(seat: delegate)
                _ = try await owner.removeSeat(seatID: delegate, key: IdempotencyKey()).completedResult()
                let page = try await owner.task(id: task)
                #expect(page.task.delegateSeatID == delegate)
                #expect(page.delegation?.seat?.name == "Named builder")
                #expect(page.delegation?.canClear == false)
            } cleanup: {
                await helper.stop()
            }
        }
    }
}
