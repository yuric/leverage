import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = TaskScreenFixtures

/// The contract editor of a task that already has a contract (HM-49, HE-25).
@MainActor
@Suite("EditContractModel")
struct EditContractModelTests {
    private let taskID = UUID(uuidString: "77777777-7777-4777-8777-777777777777")!
    private let firstID = UUID()
    private let secondID = UUID()
    private let reviewID = UUID()

    private func page(_ state: TaskState = .working) -> TaskPage {
        Fixtures.page(
            Fixtures.summary(
                state, id: taskID, title: "Fix the totals", details: "The totals are right.\n\n  For finance.\n",
                workReference: "~/work/invoices", priority: .high),
            criteria: [
                Fixtures.criterion("Totals match the lines", taskID: taskID, state: .passed, id: firstID),
                Fixtures.criterion("The page still loads", taskID: taskID, position: 2, id: secondID),
                Fixtures.criterion("A reviewer who did not build it agrees", taskID: taskID, position: 3, kind: .review, id: reviewID),
            ])
    }

    private func owner(
        edit: (@Sendable (UUID, CompleteContractRequest, IdempotencyKey) async throws -> PlainOutcome)? = nil,
        complete: (@Sendable (UUID, CompleteContractRequest, IdempotencyKey) async throws -> PlainOutcome)? = nil
    ) -> FakeOwnerAPI {
        let owner = FakeOwnerAPI()
        owner.script {
            $0.editContract = edit ?? { _, _, key in Fixtures.plain(.editContract, key: key) }
            $0.completeContract = complete ?? { _, _, key in Fixtures.plain(.completeContract, key: key) }
        }
        return owner
    }

    private func make(
        _ owner: FakeOwnerAPI, state: TaskState = .working, saved: Locked<Int> = Locked(0)
    ) -> EditContractModel {
        EditContractModel(page: page(state), api: owner, onSaved: { saved.update { $0 += 1 } })
    }

    // MARK: filled in

    @Test("the editor starts with the task's own title, details, work and criteria in order")
    func filledIn() {
        let model = make(owner())
        #expect(model.draft.title == "Fix the totals")
        #expect(model.draft.details == "The totals are right.\n\n  For finance.\n")
        #expect(model.draft.workReference == "~/work/invoices")
        #expect(model.draft.criteriaText == "Totals match the lines\nThe page still loads")
        #expect(model.state == .editing)
        #expect(model.canSave)
    }

    // Review: no agent holds a Ready task, nor an In review task no reviewer
    // has taken, so the warning says nothing about an agent stopping.
    @Test("from Working, and In review with a reviewer, it says the agent stops; from Ready or an untaken review, only Backlog")
    func warning() {
        #expect(make(owner(), state: .working).warning == .editWarning)
        #expect(make(owner(), state: .ready).warning == .editWarningNoAgent)
        #expect(make(owner(), state: .inReview).warning == .editWarningNoAgent, "no reviewer holds the review")
        let base = page(.inReview)
        let taken = TaskPage(
            task: base.task, criteria: base.criteria,
            reviews: [Review(id: UUID(), taskID: taskID, round: 0, reviewerSeatID: UUID())],
            reviewerSeatExists: true, asOfSeq: 20)
        #expect(EditContractModel(page: taken, api: owner(), onSaved: {}).warning == .editWarning)
        #expect(make(owner(), state: .backlog).warning == nil)
        #expect(AddTaskCopy.editWarning.text
            == "The agent stops and the task goes back to Backlog. What has passed stays passed if you leave it as it is.")
        #expect(AddTaskCopy.editWarningNoAgent.text
            == "The task goes back to Backlog. What has passed stays passed if you leave it as it is.")
    }

    @Test("Edit and send writes new tags once under the edit key")
    func editsTagsOnce() async throws {
        let api = owner()
        let model = make(api, state: .backlog)
        model.draft.tags = [TagDraft(kind: .warning, statement: "Use the sample.")]
        await model.saveAndSend()
        #expect(api.calls.map(\.operation) == [.editContract, .completeContract])
        let first = try api.call(at: 0)
        #expect(first.body?["tags"]?.arrayValue?.first?["statement"]?.stringValue == "Use the sample.")
        #expect(try api.call(at: 1).body?["tags"] == nil)
    }

    @Test("Add task includes its full tag set and the following Complete contract preserves it")
    func addsTagsOnce() {
        var draft = ContractDraft()
        let target = UUID()
        draft.tags = [TagDraft(kind: .blocked, taskID: target, title: "Source")]
        #expect(draft.addRequest(projectID: nil).tags == [ContractTag(kind: .blocked, targetTaskID: target)])
        #expect(draft.ideaRequest(projectID: nil).tags == draft.addRequest(projectID: nil).tags)
        #expect(draft.completeRequest().tags == nil)
    }

    // MARK: Save

    @Test("Save sends Edit contract alone for this task, with every field of the form, and tells the page when it worked")
    func save() async throws {
        let owner = owner()
        let saved = Locked(0)
        let model = make(owner, saved: saved)
        model.draft.title = "Fix the totals, all of them"
        await model.save()

        #expect(owner.calls.map(\.operation) == [.editContract])
        let call = (try owner.call(at: 0))
        #expect(call.path == ["id": taskID.contractString])
        #expect(call.key != nil)
        #expect(call.body == .object([
            "title": .string("Fix the totals, all of them"),
            "details": .string("The totals are right.\n\n  For finance.\n"),
            "criteria": .array([
                .object(["text": .string("Totals match the lines"), "kind": .string("build")]),
                .object(["text": .string("The page still loads"), "kind": .string("build")]),
                .object(["text": .string("A reviewer who did not build it agrees"), "kind": .string("review")]),
            ]),
            "actions": .array([]),
            "minimum_strength_rank": .null,
            "budget_cap": .null,
            "work_reference": .string("~/work/invoices"),
        ]))
        #expect(model.state == .saved)
        #expect(saved.value == 1)
    }

    @Test("criteria left as they were are sent with their text untouched, the review one with its own words")
    func unchangedCriteria() async throws {
        let owner = owner()
        let model = make(owner)
        await model.save()
        let sent = (try owner.call(at: 0)).body?["criteria"]?.arrayValue?.compactMap { $0["text"]?.stringValue }
        #expect(sent == ["Totals match the lines", "The page still loads", "A reviewer who did not build it agrees"])
    }

    @Test("a criterion the owner changes or adds is sent as typed, and one taken out is not sent")
    func changedCriteria() async throws {
        let owner = owner()
        let model = make(owner)
        model.draft.criteriaText = "Totals match the lines\nThe page loads in a second\nDates are in order"
        await model.save()
        let sent = (try owner.call(at: 0)).body?["criteria"]?.arrayValue?.compactMap { $0["text"]?.stringValue }
        #expect(sent == [
            "Totals match the lines", "The page loads in a second", "Dates are in order",
            "A reviewer who did not build it agrees",
        ])
    }

    @Test("a task with no review criterion gets the independent review, last, as Add task gives one")
    func reviewCriterionAdded() async throws {
        let bare = Fixtures.page(
            Fixtures.summary(.ready, id: taskID, title: "Fix it"),
            criteria: [Fixtures.criterion("One thing", taskID: taskID)])
        let owner = owner()
        let model = EditContractModel(page: bare, api: owner, onSaved: {})
        await model.save()
        let criteria = (try owner.call(at: 0)).body?["criteria"]?.arrayValue ?? []
        #expect(criteria.last?["kind"] == .string("review"))
        #expect(criteria.last?["text"] == .string(AddTaskCopy.reviewCriterion.text))
    }

    // MARK: Save and send to agents

    @Test("Save and send to agents sends Edit contract and then Complete contract, each under its own key")
    func saveAndSend() async throws {
        let owner = owner()
        let saved = Locked(0)
        let model = make(owner, saved: saved)
        await model.saveAndSend()

        #expect(owner.calls.map(\.operation) == [.editContract, .completeContract])
        #expect((try owner.call(at: 0)).path == ["id": taskID.contractString])
        #expect((try owner.call(at: 1)).path == ["id": taskID.contractString])
        #expect((try owner.call(at: 0)).key != (try owner.call(at: 1)).key)
        #expect((try owner.call(at: 0)).body == (try owner.call(at: 1)).body)
        #expect(model.state == .saved)
        #expect(saved.value == 1)
    }

    @Test("a Complete contract that is pending, because a check is looking at the details, closes the editor (RD-27)")
    func completePending() async throws {
        let owner = owner(complete: { _, _, key in .pending(key: key.value, command: .completeContract) })
        let saved = Locked(0)
        let model = make(owner, saved: saved)
        await model.saveAndSend()
        #expect(model.state == .saved)
        #expect(model.failure == nil)
        #expect(saved.value == 1)
    }

    @Test("when Complete contract fails the edit stays saved, and Retry sends only Complete contract, same key")
    func completeFails() async throws {
        let attempts = Locked(0)
        let owner = owner(complete: { _, _, key in
            if attempts.update({ $0 += 1; return $0 }) == 1 { throw URLError(.networkConnectionLost) }
            return Fixtures.plain(.completeContract, key: key)
        })
        let saved = Locked(0)
        let model = make(owner, saved: saved)
        await model.saveAndSend()
        #expect(model.state == .failed(.cannotReach))
        #expect(model.savedWithoutSending)
        #expect(saved.value == 0)

        await model.saveAndSend()
        #expect(owner.calls.map(\.operation) == [.editContract, .completeContract, .completeContract])
        let completes = owner.calls.filter { $0.operation == .completeContract }
        try #require(completes.count == 2)
        #expect(completes[0].key == completes[1].key)
        #expect(model.state == .saved)
        #expect(saved.value == 1)
    }

    @Test("an edit refused sends nothing more and says so in plain words")
    func editRefused() async {
        let refusal = Refusal(code: .invalidState, ruleID: nil, reason: nil)
        let owner = owner(edit: { _, _, key in .refused(refusal, key: key.value, command: .editContract) })
        let saved = Locked(0)
        let model = make(owner, saved: saved)
        await model.saveAndSend()
        #expect(owner.calls.map(\.operation) == [.editContract])
        #expect(model.state == .failed(.refusalInvalidState))
        #expect(!model.savedWithoutSending)
        #expect(saved.value == 0)
        #expect(model.canSave)
    }

    private static let removeRefusal = "Deploy a live app can't be removed from this contract now: the hosting service may still hold a place for its app, or is taking the app down. Keep it in the contract, or cancel the task to take the app down."

    @Test("an edit refused with a reason shows that reason as the failure line, and Complete contract refused the same way too")
    func refusalReasonShown() async {
        let refusal = Refusal(code: .invalidState, ruleID: nil, reason: Self.removeRefusal)
        let editOwner = owner(edit: { _, _, key in .refused(refusal, key: key.value, command: .editContract) })
        let editModel = make(editOwner)
        await editModel.saveAndSend()
        #expect(editModel.failureLine == Self.removeRefusal)
        #expect(!editModel.savedWithoutSending)
        #expect(editModel.canSave)

        let completeOwner = owner(complete: { _, _, key in .refused(refusal, key: key.value, command: .completeContract) })
        let completeModel = make(completeOwner)
        await completeModel.saveAndSend()
        #expect(completeOwner.calls.map(\.operation) == [.editContract, .completeContract])
        #expect(completeModel.failureLine == Self.removeRefusal)
        #expect(completeModel.savedWithoutSending)
    }

    // MARK: keys, busy, title

    @Test("a Save that failed is sent again with the same key, and an edited form gets a new one")
    func keys() async throws {
        let attempts = Locked(0)
        let owner = owner(edit: { _, _, key in
            if attempts.update({ $0 += 1; return $0 }) <= 2 { throw URLError(.timedOut) }
            return Fixtures.plain(.editContract, key: key)
        })
        let model = make(owner)
        await model.save()
        await model.save()
        model.draft.title = "Another title"
        await model.save()
        let keys = owner.calls.map(\.key)
        try #require(keys.count == 3)
        #expect(keys[0] == keys[1])
        #expect(keys[1] != keys[2])
        #expect(model.state == .saved)
    }

    @Test("a form with no title cannot be saved, and sends nothing")
    func needsTitle() async {
        let owner = owner()
        let model = make(owner)
        model.draft.title = "   "
        #expect(!model.canSave)
        await model.save()
        await model.saveAndSend()
        #expect(owner.calls.isEmpty)
    }

    @Test("a second press while a save is under way does nothing")
    func busyGuard() async {
        let gate = Locked(false)
        let owner = owner(edit: { _, _, key in
            while !gate.value { try await Task.sleep(for: .milliseconds(2)) }
            return Fixtures.plain(.editContract, key: key)
        })
        let model = make(owner)
        let first = Task { await model.save() }
        #expect(await ShellFixtures.eventually { model.isBusy && owner.calls.count == 1 })
        #expect(!model.canSave)
        await model.save()
        #expect(owner.calls.count == 1)
        gate.value = true
        await first.value
        #expect(model.state == .saved)
    }

    @Test("a sign-in that ended while saving shows the sign-in line")
    func signedOut() async {
        let owner = owner(edit: { _, _, _ in throw TransportError(code: .unauthenticated, message: "no") })
        let model = make(owner)
        await model.save()
        #expect(model.state == .failed(.transportUnauthenticated))
    }

    @Test("the editor's words are the ones HM-49 gives, and use no banned word")
    func words() {
        #expect(AddTaskCopy.saveChanges.text == "Save")
        #expect(AddTaskCopy.saveAndSend.text == "Save and send to agents")
        #expect(AddTaskCopy.changeTaskTitle.text == "Change the task")
        #expect(TaskPageCopy.changeTask.text == "Change the task")
        for copy in [AddTaskCopy.saveChanges, .saveAndSend, .changeTaskTitle, .editWarning] {
            #expect(BannedTerms.found(in: copy.text).isEmpty, "\(copy.text)")
        }
    }
}

extension EditContractModelTests {
    @Test("Saving another field preserves each multiline build and review criterion", arguments: [false, true])
    func savesMultilineCriteriaIntact(suggested: Bool) async throws {
        let original = [
            CriterionInput(text: "  Inspect totals\n  and the tax breakdown."),
            CriterionInput(text: "Export records.\nKeep their order.\n"),
            CriterionInput(text: "A reviewer reads the report\nand checks both totals.", kind: .review)
        ]
        let saved = original.enumerated().map { index, entry in
            Fixtures.criterion(entry.text, taskID: taskID, position: index + 1, kind: entry.kind)
        }
        let suggestion = CompleteContractRequest(title: "Suggested report", details: nil, criteria: original, workReference: nil)
        let fields = try #require(FakeCall.json(suggestion))
        let binding = SolutionBinding(itemID: UUID(), revision: 7, choice: .editContract,
                                      shownValues: suggested ? ["contract": fields] : [:])
        let read = Fixtures.page(Fixtures.summary(.working, id: taskID), criteria: suggested ? [] : saved)
        let owner = owner()
        let editor = EditContractModel(page: read, api: owner, binding: binding, onSaved: {})
        editor.draft.title = "Updated report"
        await editor.save()
        let call = try #require(owner.calls.first { $0.operation == .editContract })
        #expect(call.body?["criteria"] == fields["criteria"])
    }
}

extension EditContractModelTests {
    @Test("The native contract editor changes one multiline criterion without splitting its neighbor")
    func typesIntoOneMultilineCriterion() async throws {
        let first = Fixtures.criterion("Keep the report\nand its sample file.", taskID: taskID, position: 1)
        let second = Fixtures.criterion("Read the sample.", taskID: taskID, position: 2)
        let read = Fixtures.page(Fixtures.summary(.working, id: taskID), criteria: [first, second])
        let owner = owner()
        let editor = EditContractModel(page: read, api: owner, onSaved: {})
        let host = NSHostingView(rootView: EditContractFields(model: editor))
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 480, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderInWithoutAnimation()
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func textEditor(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.string == second.text { return text }
            return view.subviews.lazy.compactMap { textEditor(in: $0) }.first
        }
        let field = try #require(textEditor(in: host))
        try #require(window.makeFirstResponder(field))
        let typed = "Read the sample.\nCheck each total."
        field.insertText(typed, replacementRange: NSRange(location: 0, length: (second.text as NSString).length))
        try #require(await ShellFixtures.eventually { editor.draft.individualCriteria?.last?.text == typed })
        await editor.save()
        let sent = try #require(owner.calls.first { $0.operation == .editContract }?.body?["criteria"]?.arrayValue)
        #expect(sent.compactMap { $0["text"]?.stringValue } == [first.text, typed, AddTaskCopy.reviewCriterion.text])
    }

    // MARK: Wait tags (FR-222)

    private func waitEntry(open: Bool = true, state: String = "backlog") throws -> OwnerTaskTag {
        try LeverageJSON.decoder().decode(OwnerTaskTag.self, from: Data("""
            {"tag":{"id":"\(UUID())","task_id":"\(taskID)","kind":"wait","target_task_id":"\(UUID())",
            "state":"\(open ? "open" : "resolved")","revision":2,
            "added_by_kind":"owner","added_at":"2026-12-01T00:00:00Z"},
            "related_task":{"title":"Write the schema","state":"\(state)"},
            "source_task":{"title":"Fix the totals","state":"backlog"}}
            """.utf8))
    }

    private func waitPage(offered: Bool, state: TaskState = .backlog) throws -> TaskPage {
        var page = page(state)
        page.tags = [try waitEntry()]
        page.waitTagsOffered = offered
        return page
    }

    @Test("with Wait tags not offered, an open Wait tag still shows with Resolve, Remove and Change, and Wait is not offered for a new tag")
    func waitTagsNotOffered() async throws {
        let page = try waitPage(offered: false)
        let model = EditContractModel(page: page, api: owner(), onSaved: {})
        #expect(model.draft.tags.count == 1)
        #expect(!model.allowsWaitTag)
        let existing = try #require(model.draft.tags.first)
        #expect(model.kindChoices(for: existing).contains(.wait))
        #expect(model.kindChoices(for: existing).contains(.warning))
        #expect(model.newTagKindChoices(namingTask: true) == [.warning, .blocked])

        let api = owner()
        api.script { $0.task = { _ in page } }
        let task = TaskPageModel(taskID: taskID, api: api, noteRead: { _ in })
        await task.load()
        #expect(task.allows(.resolveTag))
        #expect(task.allows(.removeTag))
        #expect(task.allows(.changeTag))
        #expect(!task.allowsWaitTag)
    }

    @Test("with Wait tags offered, Wait is a choice for a new tag that names a task and for a tag changed to Wait")
    func waitTagsOffered() throws {
        let page = try waitPage(offered: true)
        let model = EditContractModel(page: page, api: owner(), onSaved: {})
        #expect(model.allowsWaitTag)
        #expect(model.newTagKindChoices(namingTask: true) == [.warning, .blocked, .wait])
        #expect(model.newTagKindChoices(namingTask: false) == [.warning, .blocked])
        let statement = TagDraft(kind: .warning, statement: "Careful")
        #expect(!model.kindChoices(for: statement).contains(.wait))
        let naming = TagDraft(kind: .warning, taskID: UUID(), title: "Other")
        #expect(model.kindChoices(for: naming).contains(.wait))
    }

    @Test("Wait is not offered for a task that is working, in review, finishing, done or cancelled, or that has a holder")
    func waitOnlyBeforeWork() throws {
        for state in [TaskState.working, .inReview, .finishing, .done, .cancelled] {
            let model = EditContractModel(page: try waitPage(offered: true, state: state), api: owner(), onSaved: {})
            #expect(!model.allowsWaitTag, "\(state)")
        }
        for state in [TaskState.ideas, .backlog, .ready] {
            let model = EditContractModel(page: try waitPage(offered: true, state: state), api: owner(), onSaved: {})
            #expect(model.allowsWaitTag, "\(state)")
        }
        var held = Fixtures.page(Fixtures.summary(.ready, id: taskID, title: "Fix the totals", holder: UUID(), builder: UUID()))
        held.waitTagsOffered = true
        #expect(!EditContractModel(page: held, api: owner(), onSaved: {}).allowsWaitTag)
    }
}
