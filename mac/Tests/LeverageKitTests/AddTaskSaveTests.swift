import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

/// What Save task and Save as an idea send (MA-13, SM-4, MA-16, HM-48), away
/// from the app, as the end-to-end run uses it.
@Suite("AddTaskSave")
struct AddTaskSaveTests {
    private let taskID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!

    private func owner(
        complete: (@Sendable (UUID, CompleteContractRequest, IdempotencyKey) async throws -> PlainOutcome)? = nil
    ) -> FakeOwnerAPI {
        let id = taskID
        let owner = FakeOwnerAPI()
        owner.script {
            $0.addTask = { _, key in .completed(TaskCreatedResult(taskID: id), key: key.value, command: .addTask) }
            $0.completeContract = complete ?? { _, _, key in .completed(.object([:]), key: key.value, command: .completeContract) }
        }
        return owner
    }

    private func draft() -> ContractDraft {
        var draft = ContractDraft()
        draft.title = "  Fix the totals on the invoice page \n"
        draft.details = "For the finance team."
        draft.criteriaText = "Totals match the lines\n\n  \nThe page still loads"
        draft.workReference = "~/work/invoices"
        return draft
    }

    @Test("Save task sends Add task, then Complete contract with the review criterion last, each under its own key")
    func sendsBoth() async throws {
        let owner = owner()
        var save = AddTaskSave()
        let projectID = UUID()

        let saved = try await save.save(draft(), projectID: projectID, api: owner)

        #expect(saved.taskID == taskID && save.createdTaskID == taskID)
        #expect(owner.calls.map(\.operation) == [.addTask, .completeContract])
        let add = owner.calls[0]
        let complete = owner.calls[1]
        #expect(add.key == save.addKey && complete.key == save.completeKey && add.key != complete.key)
        #expect(add.body == FakeCall.json(draft().addRequest(projectID: projectID)))
        #expect(complete.path == ["id": taskID.contractString])
        let request = draft().completeRequest()
        #expect(complete.body == FakeCall.json(request))
        #expect(request.title == "Fix the totals on the invoice page")
        #expect(request.criteria.map(\.text) == ["Totals match the lines", "The page still loads", ContractDraft.reviewCriterion])
        #expect(request.criteria.map(\.kind) == [.build, .build, .review])
    }

    @Test("a Complete contract that waits for a rule's check is taken, and its answer is returned")
    func pendingIsTaken() async throws {
        let owner = owner { _, _, key in .pending(key: key.value, command: .completeContract) }
        var save = AddTaskSave()
        let saved = try await save.save(draft(), projectID: nil, api: owner)
        #expect(saved.contract.outcome == .pending)
    }

    @Test("after a refused Complete contract, the next save sends only Complete contract, under the same key")
    func retryCompletesOnly() async throws {
        let refusing = Locked(true)
        let owner = owner { _, _, key in
            if refusing.value {
                return .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value, command: .completeContract)
            }
            return .completed(.object([:]), key: key.value, command: .completeContract)
        }
        var save = AddTaskSave()
        do {
            try await save.save(draft(), projectID: nil, api: owner)
            Issue.record("the refusal was not thrown")
        } catch {
            #expect(error is LeverageClientError)
        }
        let firstKey = try #require(save.completeKey)
        #expect(save.createdTaskID == taskID)

        refusing.update { $0 = false }
        try await save.save(draft(), projectID: nil, api: owner)
        #expect(owner.calls.map(\.operation) == [.addTask, .completeContract, .completeContract])
        #expect(owner.calls[2].key == firstKey)

        save.forgetKeys()
        #expect(save.addKey == nil && save.completeKey == nil && save.createdTaskID == taskID)
        try await save.save(draft(), projectID: nil, api: owner)
        #expect(owner.calls.count == 4 && owner.calls[3].operation == .completeContract && owner.calls[3].key != firstKey)
    }

    private func failure(_ body: () async throws -> some Any) async -> AddTaskSave.Failure? {
        do {
            _ = try await body()
            return nil
        } catch {
            return error as? AddTaskSave.Failure
        }
    }

    @Test("a draft with no title or an undescribed action sends nothing")
    func incompleteSendsNothing() async {
        let owner = owner()
        var save = AddTaskSave()
        var untitled = draft()
        untitled.title = " \n"
        #expect(await failure { try await save.save(untitled, projectID: nil, api: owner) } == .incomplete)
        var undescribed = draft()
        undescribed.actions = [OutwardActionDraft(kind: .publish, description: "  ")]
        #expect(undescribed.hasIncompleteActions && !undescribed.isComplete)
        #expect(await failure { try await save.saveAsIdea(undescribed, projectID: nil, api: owner) } == .incomplete)
        #expect(owner.calls.isEmpty)
    }

    @Test("Save as an idea sends Add task alone, into Ideas, and keeps its key for a repeat")
    func idea() async throws {
        let owner = owner()
        var save = AddTaskSave()
        let id = try await save.saveAsIdea(draft(), projectID: nil, api: owner)
        #expect(id == taskID)
        #expect(owner.calls.map(\.operation) == [.addTask])
        #expect(owner.calls[0].body == FakeCall.json(draft().ideaRequest(projectID: nil)))
        #expect(owner.calls[0].key == save.ideaKey && save.createdTaskID == nil)
        save.forgetAddKeys()
        #expect(save.ideaKey == nil)
    }
}
