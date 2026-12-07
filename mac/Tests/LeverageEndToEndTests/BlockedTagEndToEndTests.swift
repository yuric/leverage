import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

extension LeverageEndToEnd {
    @Suite("A blocked claim")
    struct BlockedTagEndToEndTests {
        @Test("the stand-in builder resolves the tag before running a criterion, then submits")
        func resolvesBeforeBuilding() async throws {
            let folder = try TestFolder("blocked-claim")
            let tools = try StandIns.copy(into: folder.url)
            let work = try folder.folder("work")
            let owner = try await EndToEnd.owner()
            try await owner.turnShippedRulesOff()
            let helperToken = try #require(try await owner.issueHelperToken(name: "Blocked claim Mac", idempotencyKey: IdempotencyKey().value))
            try folder.record(secrets: [EndToEnd.ownerPassword, owner.transport.token ?? "", helperToken,
                                        StandIns.statusEmail, StandIns.statusOrganisation].filter { !$0.isEmpty })
            let follower = try await EventFollower.fromNow(owner: owner)
            let helper = try await RunningHelper(token: helperToken, folder: folder, tools: tools)
            try await withCleanup {
                let login = try await owner.addLogin(.claude, name: "Blocked claim login")
                let builder = try await owner.connect("Unblocking agent", role: .builder, login: login)
                try await owner.waitUntilRunning([builder])
                let title = "Make the example available"
                var add = AddTaskRequest(title: title, workReference: work.path, state: .backlog)
                add.tags = [ContractTag(kind: .blocked, statement: "The example needs to be made available.")]
                let created = try await owner.addTask(add, key: IdempotencyKey()).completedResult()
                let id = try #require(created?.taskID)
                let contract = CompleteContractRequest(title: title, details: "Make the sample available in its work folder.",
                    criteria: [CriterionInput(text: "criterion-1.txt exists."),
                    CriterionInput(text: "An independent reviewer agrees.", kind: .review)], workReference: work.path)
                _ = try await owner.completeContract(taskID: id, contract, key: IdempotencyKey()).completedResult()
                _ = try await follower.wait(for: "task.submitted", deadline: 120,
                    failing: { $0.taskID == id && [.taskCancelled, .taskReleased].contains($0.type) },
                    where: { $0.taskID == id && $0.type == .taskSubmitted })
                let events = await follower.events(of: id)
                let workEvents: [EventType] = [.taskTagAdded, .taskClaimed, .taskTagResolved, .criterionStarted, .criterionPassed, .taskSubmitted]
                #expect(events.map(\.type).filter(workEvents.contains) == workEvents)
                let page = try await owner.task(id: id)
                let tag = try #require(page.tags?.first?.tag)
                #expect(tag.resolutionSource == .holder && tag.revision == 2)
                #expect(tag.resolutionEvidence?.value.contains("unblocked.txt") == true)
                #expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("unblocked.txt").path))
                let reviewLogin = try await owner.addLogin(.codex, name: "Blocked claim review login")
                let reviewer = try await owner.connect("Blocked claim reviewer", role: .reviewer, login: reviewLogin)
                try await owner.waitUntilRunning([reviewer])
                _ = try await follower.wait(for: "the reviewed task reaches Done", deadline: 120) {
                    $0.taskID == id && $0.type == .taskDone
                }
                let review = try #require(try tools.calls().flatMap(\.argv).first {
                    $0.hasPrefix("You are reviewing a task's work for Leverage.")
                })
                #expect(review.contains("> Resolved by: holder") && review.contains("> Evidence: unblocked.txt"))
                try await owner.stopAndWait(seat: reviewer)
                try await owner.stopAndWait(seat: builder)
            } cleanup: { await helper.stop() }
        }
    }
}
