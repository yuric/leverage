import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

private typealias Fixtures = NeedsYouFixtures

/// "Waits for a cancelled task" (FR-224): a task whose Wait tag names a
/// cancelled task is never offered until the owner chooses.
@MainActor
@Suite("Needs you: a wait on a cancelled task")
struct WaitCancelledNeedsYouTests {
    private let cancelledID = UUID(uuidString: "00000000-0000-4000-8000-0000000000c1")!
    private let choices: [InboxChoice] = [.removeWait, .openTask, .cancel, .other]

    private func item(facts: [String: JSONValue]? = nil) -> InboxItem {
        Fixtures.item(
            .waitCancelled, seq: 5, choices: choices,
            facts: facts ?? ["cancelled_task_ids": .array([.string(cancelledID.contractString)])])
    }

    private func loaded(_ item: InboxItem) async throws -> (NeedsYouModel, FakeOwnerAPI, NeedsYouRow) {
        let owner = Fixtures.owner(open: Locked([item]))
        owner.script { $0.removeWait = { _, key in TaskScreenFixtures.plain(.removeWait, key: key) } }
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in }, timing: .quick)
        await model.load()
        return (model, owner, try #require(model.rows.first))
    }

    @Test("the item says the task waits for a cancelled task, names it, and says when it closes")
    func copy() async throws {
        let (_, _, row) = try await loaded(item())
        #expect(row.heading == "Waits for a cancelled task")
        #expect(row.body.hasPrefix("“Fix the totals on the invoice page” still waits for “"))
        #expect(row.body.contains("which was cancelled"))
        #expect(NeedsYouCopy.needed(for: .waitCancelled) == "This closes when the wait is removed or changed, or the task is cancelled.")
        #expect(NeedsYouWords.settledHeading(kind: .waitCancelled) == "Waits for a cancelled task")
        #expect(AnalyticsCopy.item(.waitCancelled).text == "Tasks waiting for a cancelled task")
    }

    @Test("an item with no facts still reads, without naming a task")
    func unknownCancelled() async throws {
        let (_, _, row) = try await loaded(item(facts: [:]))
        #expect(row.body.contains("still waits for a cancelled task"))
    }

    @Test("the buttons follow the contract's order, and Remove the wait sends remove_wait with no values")
    func choiceMapping() async throws {
        let (model, owner, row) = try await loaded(item())
        #expect(row.buttons.map(\.action) == [.removeWait, .openTask, .cancelTask])
        #expect(row.buttons.first?.label == "Remove the wait")
        await model.perform(.removeWait, on: row.id)
        let call = try #require(Fixtures.calls(owner, .removeWait).first)
        #expect(call.path == ["id": Fixtures.taskID.contractString])
    }

    @Test("remove_wait is a bodiless owner POST to the task's remove-wait path")
    func operationPath() {
        let operation = ContractOperation.removeWait
        #expect(operation.method == .post)
        #expect(operation.path == "/v1/owner/tasks/{id}/remove-wait")
    }
}
