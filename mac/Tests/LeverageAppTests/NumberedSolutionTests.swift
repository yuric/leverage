import AppKit
import Foundation
import SwiftUI
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

@MainActor
struct NumberedSolutionTests {
    private func item(_ kind: NeedsYouItem, choices: [InboxSolution], id: UUID = UUID(), revision: Int = 1) -> InboxItem {
        var item = NeedsYouFixtures.item(kind, seq: 1, id: id, choices: choices.map(\.choice))
        item.solutions = choices
        item.revision = revision
        return item
    }

    @Test func clickRetainsOriginalAmountAndRevisionUntilTheEditorSubmits() async throws {
        let cap = InboxSolution(choice: .raiseCap, text: "Raise the cap to $12.", shownValues: ["budget_cap": .number(12)])
        var shown = item(.taskBudgetReached, choices: [cap])
        let open = Locked([shown])
        let owner = NeedsYouFixtures.owner(open: open)
        let page = Self.budgetPage(shown.aboutID)
        owner.script {
            $0.task = { _ in page }
            $0.submitSolution = { _, key in .refused(
                Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value, command: .changeTaskCap) }
        }
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in }, locale: Locale(identifier: "en_US"))
        let row = model.row(for: shown)
        await model.pick(number: 1, on: row)
        #expect(model.solutionText == "12.00")
        shown.revision = 2
        open.value = [shown]
        await model.load()
        model.solutionText = "18"
        await model.confirmSolution()
        let call = try #require(owner.calls.last { $0.operation == .changeTaskCap })
        #expect(call.body?["binding"]?["revision"] == .number(1))
        #expect(call.body?["binding"]?["shown_values"]?["budget_cap"] == .number(12))
        #expect(call.body?["budget_cap"] == .number(18))
        #expect(model.failure(for: row.id) != nil)
    }

    @Test(arguments: [false, true])
    func raiseNeedsAnAmountAboveTheCurrentCapAndSpend(recommended: Bool) async throws {
        let option = InboxSolution(choice: .raiseCap, text: "Raise the cap.", recommended: recommended)
        let shown = item(.taskBudgetReached, choices: [option])
        let owner = NeedsYouFixtures.owner(open: Locked([shown]))
        let page = Self.budgetPage(shown.aboutID, spent: 20)
        owner.script {
            $0.task = { _ in page }
            $0.submitSolution = { _, key in .completed(nil, key: key.value, command: .changeTaskCap) }
        }
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in }, locale: Locale(identifier: "en_US"))
        await model.pick(number: 1, on: model.row(for: shown))
        #expect(model.solutionText.isEmpty)
        for bad in ["", " ", "invalid", "0", "9", "10", "15", "20", "20.0000001"] {
            model.solutionText = bad
            #expect(!model.canConfirmSolution)
        }
        model.solutionText = "20"
        await model.confirmSolution()
        #expect(owner.calls.allSatisfy { $0.operation != .changeTaskCap })

        model.solutionText = "20.000001"
        #expect(model.canConfirmSolution)
        await model.confirmSolution()
        let command = try #require(owner.calls.first { $0.operation == .changeTaskCap })
        #expect(command.body?["budget_cap"] == .number(20.000001))
        #expect(command.body?["binding"]?["shown_values"] == .object([:]))
    }

    @Test func aNewCapMustExceedTheCurrentCapAndTheServerCanRejectAnAmountInline() async throws {
        let shown = item(.taskBudgetReached, choices: [InboxSolution(choice: .raiseCap, text: "Raise the cap.")])
        let owner = NeedsYouFixtures.owner(open: Locked([shown]))
        let page = Self.budgetPage(shown.aboutID, cap: 20)
        let reason = "Enter a cap above both the current cap and the reported spend, with up to six decimal places."
        owner.script {
            $0.task = { _ in page }
            $0.submitSolution = { _, key in .refused(
                Refusal(code: .invalidState, ruleID: nil, reason: reason), key: key.value, command: .changeTaskCap) }
        }
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in }, locale: Locale(identifier: "en_US"))
        await model.pick(number: 1, on: model.row(for: shown))
        model.solutionText = "15"
        #expect(!model.canConfirmSolution)
        model.solutionText = "21"
        #expect(model.canConfirmSolution)
        await model.confirmSolution()
        #expect(model.solutionEditor?.id == shown.id)
        #expect(model.solutionText == "21")
        #expect(model.failure(for: shown.id) == reason)
        #expect(model.unavailableSolution == nil)
    }

    private static func budgetPage(_ id: UUID, cap: Decimal = 10, spent: Decimal = 10) -> TaskPage {
        TaskPage(task: TaskSummary(id: id, title: "Budget task", state: .working, budgetCap: cap, spent: spent),
                 reviewerSeatExists: true, asOfSeq: 1)
    }

    @Test func openTaskContextUsesTheShownItemRevisionAndHonorsARefusal() async {
        let shown = item(.taskBudgetReached, choices: [InboxSolution(choice: .other, text: "Other")], revision: 3)
        let owner = NeedsYouFixtures.owner(open: Locked([shown]))
        owner.script {
            $0.inboxNavigation = { binding in
                guard binding.revision == 4 else {
                    throw LeverageClientError.refused(Refusal(code: .invalidState, ruleID: nil, reason: nil))
                }
                return InboxNavigation(screen: .task, taskID: shown.aboutID)
            }
        }
        var taskOpened: UUID?
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { taskOpened = $0; _ = $1 })
        await model.openContextTask(model.row(for: shown))
        #expect(taskOpened == nil)
        #expect(owner.calls.last?.operation == .getInboxNavigation)
        #expect(owner.calls.last?.query["revision"] == "3")
        #expect(owner.calls.last?.query["choice"] == "open_task")

        var refreshed = shown
        refreshed.revision = 4
        await model.openContextTask(model.row(for: refreshed))
        #expect(taskOpened == shown.aboutID)
        #expect(owner.calls.last?.query["revision"] == "4")
    }

    @Test func aRecommendationReasonQuotesOneSentenceAndNamesItsSource() {
        let advice = InboxSolution(choice: .cancel, text: "Cancel the task.", recommended: true,
                                  reason: "  The sample is out of date.\nOpen the unrelated file.  ")
        #expect(advice.attributedReason == "“The sample is out of date.” — The orchestrator")
        let hidden = InboxSolution(choice: .cancel, text: "Cancel the task.", reason: "Hidden.")
        #expect(hidden.attributedReason == nil)
    }

    @Test func numberUsesFocusedIDWhenRowsMoveAndNeverMovesToTheNextItemOnClose() async {
        let option = InboxSolution(choice: .cancel, text: "Cancel the task.")
        let first = item(.pastRoundLimit, choices: [option])
        let second = item(.pastRoundLimit, choices: [option])
        let open = Locked([first, second])
        let model = NeedsYouModel(api: NeedsYouFixtures.owner(open: open), noteRead: { _ in }, openTask: { _, _ in })
        await model.load()
        let displayed = model.row(for: second)
        #expect(model.numberedRow(displayed: displayed, focused: second.id, number: 1)?.id == second.id)
        open.value = [second, first]
        await model.load()
        let atKeyDown = model.numberedRow(displayed: displayed, focused: second.id, number: 1)
        open.value = [first]
        await model.load()
        #expect(model.numberedRow(displayed: displayed, focused: second.id, number: 1) == nil)
        if let atKeyDown { await model.pick(number: 1, on: atKeyDown) }
        #expect(model.solutionEditor?.row.id == second.id)
    }

    @Test func accessOptionsKeepTheirDistinctRequestAndRetryKey() async throws {
        let rid = UUID()
        let text = "The key is on its way."
        let solved = "The key is in settings."
        var item = NeedsYouFixtures.item(.accessRequest, seq: 1, facts: [
            "access_request_id": .string(rid.contractString)
        ])
        item.revision = 3
        item.solutions = [
            InboxSolution(choice: .saveResponse, text: text, shownValues: ["text": .string(text), "settles": .bool(false)]),
            InboxSolution(choice: .markAccessGranted, text: solved, shownValues: ["text": .string(solved), "settles": .bool(true)]),
            InboxSolution(choice: .other, text: "Other")
        ]
        let owner = NeedsYouFixtures.owner(open: Locked([item]))
        let attempts = Locked(0)
        owner.script {
            $0.submitSolution = { command, key in
                if attempts.update({ $0 += 1; return $0 }) == 1 { throw URLError(.networkConnectionLost) }
                let name: CommandName = command.operation == .grantAccess ? .grantAccess : .saveAccessResponse
                return .completed(nil, key: key.value, command: name)
            }
        }
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in })
        let row = model.row(for: item)
        await model.pick(number: 1, on: row)
        await model.pick(number: 1, on: row)
        await model.pick(number: 2, on: row)
        await model.pick(number: 3, on: row)
        #expect(model.otherFocus == row.id)
        model.typeOther(" Still waiting ", on: row)
        await model.submitOther(on: row.id)
        model.typeOther(" Key installed ", on: row)
        await model.submitOther(on: row.id, settles: true)
        let saved = owner.calls.filter { $0.operation == .saveAccessResponse }
        let granted = owner.calls.filter { $0.operation == .grantAccess }
        try #require(saved.count == 3 && granted.count == 2)
        #expect(saved.allSatisfy { $0.path["rid"] == rid.contractString })
        #expect(saved[0].key == saved[1].key && saved[1].key != saved[2].key)
        #expect(saved[2].body?["binding"]?["shown_values"] == .object(["text": .string("Still waiting"), "settles": .bool(false)]))
        #expect(granted[0].body?["note"] == .string(solved))
        #expect(granted[1].body?["note"] == .string("Key installed"))
        #expect(granted[1].body?["binding"]?["shown_values"]?["settles"] == .bool(true))
        #expect(granted.allSatisfy { $0.body?["access_request_id"] == .string(rid.contractString) })
    }

    @Test func otherRoutesQuestionCommentAndEachScopeOfPrivateNote() async throws {
        let other = InboxSolution(choice: .other, text: "Other")
        let question = UUID()
        for (kind, scope, operation) in [
            (NeedsYouItem.questionPassedOn, InboxAboutKind.task, ContractOperation.answerQuestion),
            (.approval, .task, .addTaskComment), (.projectBudgetReached, .project, .addInboxNote),
            (.agentRestartFailed, .seat, .addInboxNote), (.agentTasksAtLimit, .workspace, .addInboxNote)
        ] {
            var item = NeedsYouFixtures.item(kind, seq: 1, facts: ["question_id": .string(question.contractString)], about: scope)
            item.revision = 5
            item.solutions = [other]
            let owner = NeedsYouFixtures.owner(open: Locked([item]))
            owner.script {
                $0.submitSolution = { _, key in .completed(nil, key: key.value, command: .addComment) }
            }
            let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in })
            let row = model.row(for: item)
            await model.pick(number: 1, on: row)
            model.typeOther("  Owner response  ", on: row)
            await model.submitOther(on: item.id)
            let call = try #require(owner.calls.first { $0.operation == operation })
            let field = kind == .questionPassedOn ? "answer" : "text"
            #expect(call.body?[field] == .string("Owner response"))
            #expect(call.body?["binding"]?["shown_values"]?[field] == .string("Owner response"))
            #expect(call.body?["binding"]?["revision"] == .number(5))
            #expect(call.path["id"] == (operation == .answerQuestion ? question : (scope == .task ? item.aboutID : item.id)).contractString)
            #expect(model.commentedItems.contains(item.id) == (operation == .addTaskComment))
            #expect(owner.calls.allSatisfy { $0.operation.method != .post || $0.operation == operation })
        }
    }

    @Test("picking solution 2 of a question passed on answers it with that solution's text")
    func pickingSolutionTwoAnswersTheQuestionWithItsText() async throws {
        let question = UUID()
        var item = NeedsYouFixtures.item(
            .questionPassedOn, seq: 1, facts: ["question_id": .string(question.contractString)], about: .task)
        item.revision = 3
        item.solutions = [
            .init(choice: .answer, text: "Use blue.", shownValues: ["answer": .string("Use blue.")]),
            .init(choice: .answer, text: "Use green.", shownValues: ["answer": .string("Use green.")]),
            .init(choice: .other, text: "Other"),
        ]
        let owner = NeedsYouFixtures.owner(open: Locked([item]))
        owner.script {
            $0.submitSolution = { _, key in .completed(nil, key: key.value, command: .answerQuestion) }
        }
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in })
        await model.pick(number: 2, on: model.row(for: item))
        let answers = owner.calls.filter { $0.operation == .answerQuestion }
        let call = try #require(answers.first)
        #expect(answers.count == 1)
        #expect(call.path["id"] == question.contractString)
        #expect(call.body?["answer"] == .string("Use green."))
        #expect(call.body?["binding"]?["shown_values"]?["answer"] == .string("Use green."))
        #expect(call.body?["binding"]?["revision"] == .number(3))
    }

    @Test func failedTeardownRetriesTheActionFromTheDisplayedItem() async throws {
        var item = NeedsYouFixtures.appChangeFailed(seq: 1, change: "remove", tryAgain: true)
        item.revision = 4
        item.solutions = [
            .init(choice: .tryAgain, text: "Retry the teardown."),
            .init(choice: .openTask, text: "Open the task to review the live app change."),
            .init(choice: .other, text: "Other")
        ]
        let owner = NeedsYouFixtures.owner(open: Locked([item]))
        owner.script {
            $0.submitSolution = { _, key in .completed(nil, key: key.value, command: .removeApp) }
        }
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in })
        await model.load()
        let row = try #require(model.rows.first)
        await model.pick(number: 1, on: row)

        let commands = owner.calls.filter { $0.operation.method == .post }
        try #require(commands.count == 1)
        let command = commands[0]
        #expect(command.operation == .removeApp)
        #expect(command.path["id"] == NeedsYouFixtures.liveAppActionID.contractString)
        #expect(command.body?["binding"]?["item_id"] == .string(item.id.contractString))
        #expect(command.body?["binding"]?["revision"] == .number(4))
        #expect(command.body?["binding"]?["choice"] == .string("try_again"))
        #expect(command.body?["binding"]?["shown_values"] == .object([:]))
        #expect(model.rows.contains { $0.id == item.id })
    }

    @Test func subscriptionOtherSurvivesRelaunchOnThisMacWithoutAServiceCall() async throws {
        let service = FakeSubscriptionService()
        let due = SubscriptionModelTests.declined
        let store = FakeSubscriptionStore(stored: SubscriptionState.paymentDue(due))
        let subscription = SubscriptionModel(
            store: store, service: service, notifier: FakeNotifier(), account: FakeSubscriptionStore.account)
        let owner = FakeOwnerAPI()
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in },
                                  localRows: { subscription.needsYouRows },
                                  saveLocalNote: { try subscription.saveNote(for: $0, previousCount: $1, text: $2) })
        let row = try #require(model.rows.first)
        #expect(row.solutions.map(\.choice) == [.updatePaymentMethod, .openSubscription, .other])
        await model.pick(number: 3, on: row)
        model.typeOther("Check the company card.", on: row)
        await model.submitOther(on: row.id)
        let serial = try JSONEncoder.subscription.encode(store.load(account: FakeSubscriptionStore.account))
        let disk = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: serial)
        let reopened = SubscriptionModel(
            store: FakeSubscriptionStore(stored: disk), service: service, notifier: FakeNotifier(),
            account: FakeSubscriptionStore.account)
        let note = try #require(reopened.needsYouRow?.localNotes.first)
        #expect(note.text == "Check the company card.")
        #expect(note.inboxItemID == row.id)
        #expect(note.id == subscription.needsYouRow?.localNotes.first?.id)
        #expect(owner.calls.isEmpty && service.reads.value == 0 && service.portals.value.isEmpty)
        await subscription.adopt(SubscriptionSnapshot(.paymentDue(due)))
        #expect(subscription.needsYouRow?.localNotes.count == 1)
        await subscription.adopt(.none)
        #expect(store.load(account: FakeSubscriptionStore.account).localNotes.isEmpty)
    }
}

extension NumberedSolutionTests {
    @Test func reopenedItemShowsTheAcknowledgementOnlyForItsOwnTaskComment() async throws {
        let other = InboxSolution(choice: .other, text: "Other")
        let first = item(.pastRoundLimit, choices: [other], revision: 2)
        let second = item(.pastRoundLimit, choices: [other], revision: 2)
        let owner = NeedsYouFixtures.owner(open: Locked([first, second]))
        let comment = TaskScreenFixtures.event(.commentAdded, seq: 5, taskID: first.aboutID, actorKind: .owner)
        let revised = EventRecord(id: UUID(), workspaceID: comment.workspaceID, seq: 6, at: comment.at,
                                  type: .inboxRevised, actorKind: .app, taskID: first.aboutID,
                                  subjectKind: .inboxItem, subjectID: first.id, causeID: comment.id)
        owner.script {
            $0.task = { id in TaskScreenFixtures.page(TaskScreenFixtures.summary(.working, id: id), events: [comment, revised]) }
        }
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in })
        await model.load()
        #expect(model.rows.first { $0.id == first.id }?.hasTaskComment == true)
        #expect(model.rows.first { $0.id == second.id }?.hasTaskComment == false)
        #expect(owner.calls.filter { $0.operation == .getTask }.count == 1)
    }

    @Test func contractSuggestionsRemainEditableAndOnlyTheChosenCommandRuns() async throws {
        let other = InboxSolution(choice: .other, text: "Other")
        let original: [String: JSONValue] = [
            "title": .string("Suggested title"), "details": .null, "work_reference": .null,
            "actions": .array([.object(["kind": .string("publish"), "description": .string("Publish sample")])]),
            "criteria": .array([.object(["text": .string("Check the report"), "kind": .string("build")])]),
            "minimum_strength_rank": .number(2), "budget_cap": .number(10.123456)
        ]
        for choice in [InboxChoice.editContract, .completeContract] {
            let options = [InboxSolution(choice: choice, text: "Update the task.", shownValues: ["contract": .object(original)]), other]
            let item = item(choice == .completeContract ? .agentTaskIncomplete : .pastRoundLimit, choices: options, revision: 9)
            let owner = NeedsYouFixtures.owner(open: Locked([item]))
            owner.script {
                $0.task = { id in TaskScreenFixtures.page(TaskScreenFixtures.summary(.working, id: id)) }
                $0.editContract = { _, _, key in .completed(nil, key: key.value, command: .editContract) }
                $0.completeContract = { _, _, key in .completed(nil, key: key.value, command: .completeContract) }
            }
            let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in })
            await model.pick(number: 1, on: model.row(for: item))
            let editor = try #require(model.contractEditor)
            #expect(editor.hasSuggestedContract && editor.draft.title == "Suggested title")
            #expect(editor.draft.actions.map(\.description) == ["Publish sample"])
            editor.draft.title = "Edited title"
            editor.draft.actions = []
            editor.draft.spendingLimit = "16"
            await editor.saveAndSend()
            let commands = owner.calls.filter { $0.operation.method == .post }
            try #require(commands.count == 1)
            let command = commands[0]
            #expect(command.operation == (choice == .completeContract ? .completeContract : .editContract))
            #expect(command.body?["binding"]?["revision"] == .number(9))
            #expect(command.body?["binding"]?["shown_values"]?["contract"] == .object(original))
            #expect(command.body?["title"] == .string("Edited title"))
            #expect(command.body?["actions"] == .array([]))
            #expect(command.body?["budget_cap"] == .number(16))
        }
    }

    @Test func aNumberKeyUsesTheDisplayedRevisionBeforeRedrawAndThroughConfirmation() async throws {
        let assigned = item(.accessRequest, choices: [.init(choice: .cancel, text: "Cancel the task.")], revision: 8)
        let rig = ShellRig()
        let open = Locked([assigned])
        rig.owner.script {
            $0.board = { NeedsYouFixtures.board() }
            $0.credentials = { NeedsYouFixtures.credentials() }
            $0.listInbox = { _, _ in NeedsYouFixtures.page(open.value) }
            $0.submitSolution = { _, key in .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil),
                                                     key: key.value, command: .cancel) }
        }
        let context = ScreenContext(owner: rig.owner, feed: EventFeed(owner: rig.owner),
                                    health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        context.navigator.open(inboxItem: assigned.id)
        await context.needsYou.load()
        // Keep the old on-screen value mounted while a newer inbox read completes.
        let displayed = context.needsYou.row(for: assigned)
        let host = NSHostingView(rootView: CommandMenuHost(context: context) {
            NeedsYouRowView(row: displayed, model: context.needsYou, isSelected: true)
                .environment(context)
        })
        let window = NumberKeyWindow(contentRect: NSRect(x: -9000, y: -9000, width: 440, height: 240),
                                     styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderInWithoutAnimation()
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let monitor = try #require(keyMonitor(in: host))
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        host.addSubview(field)
        try #require(window.makeFirstResponder(field))
        #expect(!monitor.route(key))
        _ = window.makeFirstResponder(nil)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                             backing: .buffered, defer: false)
        window.beginSheet(sheet, completionHandler: nil)
        #expect(!monitor.route(key))
        window.endSheet(sheet)
        try #require(await ShellFixtures.eventually { window.attachedSheet == nil })
        var newer = assigned
        newer.revision = 10
        newer.solutions = [InboxSolution(choice: .allowAnotherRound, text: "Try again."),
                           InboxSolution(choice: .cancel, text: "Cancel the task.")]
        open.value = [newer]
        await context.needsYou.load()
        #expect(monitor.route(key))
        try #require(await ShellFixtures.eventually(timeout: .seconds(1)) { context.needsYou.solutionEditor?.id == assigned.id })
        open.value = []
        await context.needsYou.load()
        #expect(!monitor.route(key))
        await context.needsYou.confirmSolution()
        let calls = rig.owner.calls.filter { $0.operation == .cancelTask }
        try #require(calls.count == 1)
        #expect(calls[0].body?["binding"]?["item_id"] == .string(assigned.id.contractString))
        #expect(calls[0].body?["binding"]?["revision"] == .number(8))
        let neighbor = item(.pastRoundLimit, choices: [.init(choice: .cancel, text: "Cancel this task.")])
        open.value = [neighbor]
        await context.needsYou.load()
        context.navigator.open(inboxItem: neighbor.id)
        #expect(!monitor.route(key))
        #expect(context.needsYou.solutionEditor == nil)
        #expect(rig.owner.calls.filter { $0.operation == .cancelTask }.count == 1)

    }
}

extension NumberedSolutionTests {
    @Test func duplicateFloorCardsKeepOneOtherFieldAndTheOriginalRevision() {
        var entry = item(.projectBudgetReached, choices: [.init(choice: .other, text: "Other")], revision: 2)
        let model = NeedsYouModel(api: FakeOwnerAPI(), noteRead: { _ in }, openTask: { _, _ in })
        let left = UUID(), right = UUID()
        model.focusOther(on: model.row(for: entry), sourceID: left)
        model.typeOther("Review next week", on: model.row(for: entry), sourceID: left)
        entry.revision = 3
        model.focusOther(on: model.row(for: entry), sourceID: right)
        #expect(model.otherSourceID == right)
        #expect(model.otherDrafts[entry.id]?.sourceID == right)
        #expect(model.otherDrafts[entry.id]?.text == "Review next week")
        #expect(model.otherDrafts[entry.id]?.pick.binding?.revision == 2)
    }

    @Test func anImmediateStalePickReportsTheClosedItemAfterItLeavesTheList() async {
        let entry = item(.pastRoundLimit, choices: [.init(choice: .allowAnotherRound, text: "Try again.")], revision: 3)
        let owner = NeedsYouFixtures.owner(open: Locked([]))
        owner.script {
            $0.submitSolution = { _, key in .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil),
                                                     key: key.value, command: .allowAnotherRound) }
        }
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in })
        let row = model.row(for: entry)
        await model.pick(number: 1, on: row)
        #expect(model.rows.isEmpty)
        #expect(model.unavailableSolution == row.heading)
    }

    @Test func connectingTheReviewerBindsOnlyConnectAndPreservesTheSuggestedAgent() async throws {
        let suggested: [String: JSONValue] = ["name": .string("Reviewer one"), "role": .string("reviewer")]
        let binding = SolutionBinding(itemID: UUID(), revision: 2, choice: .connectSeat, shownValues: ["agent": .object(suggested)])
        let owner = FakeOwnerAPI()
        owner.script {
            $0.connectSeat = { _, key in .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat) }
        }
        let model = ConnectAgentModel(api: owner, copy: { _ in }, onConnected: {}, binding: binding)
        #expect(model.name == "Reviewer one" && model.role == .reviewer)
        model.name = "Reviewer two"
        await model.connect()
        let connect = try #require(owner.calls.first { $0.operation == .connectSeat })
        #expect(connect.body?["binding"]?["shown_values"]?["agent"] == .object(suggested))
        #expect(connect.body?["binding"]?["revision"] == .number(2))
        #expect(connect.body?["name"] == .string("Reviewer two"))
        #expect(owner.calls.filter { $0.operation != .connectSeat }.allSatisfy { $0.body?["binding"] == nil })
    }
}

extension NumberedSolutionTests {
    @Test func activatingTheShownButtonKeepsItsSnapshotWhenTheServerHasChanged() async throws {
        let visible = item(.pastRoundLimit, choices: [.init(choice: .allowAnotherRound, text: "Try again.")], revision: 2)
        var updated = visible
        updated.revision = 3
        let owner = NeedsYouFixtures.owner(open: Locked([updated]))
        owner.script {
            $0.submitSolution = { _, key in .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil),
                                                     key: key.value, command: .allowAnotherRound) }
        }
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in })
        let host = NSHostingView(rootView: NeedsYouOptions(row: model.row(for: visible), model: model))
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 440, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderInWithoutAnimation()
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let point = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let click = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(click)
        }
        try #require(await ShellFixtures.eventually(timeout: .seconds(2)) { model.failure(for: visible.id) != nil })
        let calls = owner.calls.filter { $0.operation == .allowAnotherRound }
        try #require(calls.count == 1)
        #expect(calls[0].body?["binding"]?["revision"] == .number(2))
    }

}

private final class NumberKeyWindow: NSWindow {
    // Test windows can receive their own events even on a locked CI machine.
    override var isKeyWindow: Bool { true }
}

@MainActor
private func keyMonitor(in view: NSView) -> MainWindowKeyMonitor? {
    (view as? MainWindowKeyMonitor) ?? view.subviews.lazy.compactMap { keyMonitor(in: $0) }.first
}
