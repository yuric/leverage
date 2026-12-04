import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

/// A numbered option chosen from the command menu does exactly what the same option's button on the item's
/// card does: the same operation, path, body and binding, and a retry key.
@MainActor
@Suite("Command menu item options")
struct CommandMenuItemOptionTests {
    struct Case: CustomTestStringConvertible, Sendable {
        let name: String
        let kind: NeedsYouItem
        let about: InboxAboutKind
        let aboutID: UUID
        let facts: [String: JSONValue]
        let solutions: [InboxSolution]
        let number: Int
        let operation: ContractOperation
        /// What the owner types into the editor the option opens, when it opens one.
        let typed: String?
        var testDescription: String { name }
    }

    private nonisolated static let taskID = UUID(uuidString: "b1b1b1b1-1111-4111-8111-b1b1b1b1b1b1")!
    private nonisolated static let projectID = UUID(uuidString: "b2b2b2b2-2222-4222-8222-b2b2b2b2b2b2")!
    private nonisolated static let questionID = UUID(uuidString: "b3b3b3b3-3333-4333-8333-b3b3b3b3b3b3")!
    private nonisolated static let accessID = UUID(uuidString: "b4b4b4b4-4444-4444-8444-b4b4b4b4b4b4")!
    private nonisolated static let itemID = UUID(uuidString: "b5b5b5b5-5555-4555-8555-b5b5b5b5b5b5")!

    private nonisolated static let accessSolutions = [
        InboxSolution(choice: .saveResponse, text: "On its way.",
                      shownValues: ["text": .string("On its way."), "settles": .bool(false)]),
        InboxSolution(choice: .markAccessGranted, text: "Done.",
                      shownValues: ["text": .string("Done."), "settles": .bool(true)]),
        InboxSolution(choice: .other, text: "Other"),
    ]

    nonisolated static let cases: [Case] = [
        Case(
            name: "question passed on: a suggested answer", kind: .questionPassedOn, about: .task, aboutID: taskID,
            facts: ["question_id": .string(questionID.contractString)],
            solutions: [
                InboxSolution(choice: .answer, text: "Use blue.", shownValues: ["answer": .string("Use blue.")]),
                InboxSolution(choice: .answer, text: "Use green.", shownValues: ["answer": .string("Use green.")]),
                InboxSolution(choice: .other, text: "Other"),
            ], number: 2, operation: .answerQuestion, typed: nil),
        Case(
            name: "access request: save the response", kind: .accessRequest, about: .task, aboutID: taskID,
            facts: ["access_request_id": .string(accessID.contractString)],
            solutions: accessSolutions, number: 1, operation: .saveAccessResponse, typed: nil),
        Case(
            name: "access request: mark access granted", kind: .accessRequest, about: .task, aboutID: taskID,
            facts: ["access_request_id": .string(accessID.contractString)],
            solutions: accessSolutions, number: 2, operation: .grantAccess, typed: nil),
        Case(
            name: "task budget reached: raise the cap", kind: .taskBudgetReached, about: .task, aboutID: taskID,
            facts: [:],
            solutions: [
                InboxSolution(choice: .raiseCap, text: "Raise the cap to $12.", shownValues: ["budget_cap": .number(12)]),
                InboxSolution(choice: .other, text: "Other"),
            ], number: 1, operation: .changeTaskCap, typed: "15"),
        Case(
            name: "past the round limit: allow another round", kind: .pastRoundLimit, about: .task, aboutID: taskID,
            facts: ["round": .number(3)],
            solutions: [
                InboxSolution(choice: .allowAnotherRound, text: "Allow another round."),
                InboxSolution(choice: .other, text: "Other"),
            ], number: 1, operation: .allowAnotherRound, typed: nil),
        Case(
            name: "project budget reached: change the budget", kind: .projectBudgetReached, about: .project,
            aboutID: projectID, facts: [:],
            solutions: [
                InboxSolution(choice: .changeBudget, text: "Raise the budget to $20.", shownValues: ["budget": .number(20)]),
                InboxSolution(choice: .other, text: "Other"),
            ], number: 1, operation: .changeBudget, typed: nil),
    ]

    private enum Route { case card, menu }

    /// Picks the option on a fresh rig through `route` and returns the one call that carried it out.
    private func submitted(_ test: Case, via route: Route) async throws -> FakeCall {
        var item = NeedsYouFixtures.item(
            test.kind, seq: 4, id: Self.itemID, task: test.aboutID, facts: test.facts, about: test.about)
        item.revision = 3
        item.solutions = test.solutions
        let open = item
        let rig = ShellRig()
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        let page = TaskPage(
            task: TaskSummary(id: test.aboutID, title: "Budget task", state: .working, budgetCap: 10, spent: 10),
            reviewerSeatExists: true, asOfSeq: 5)
        rig.owner.script {
            $0.task = { _ in page }
            $0.listInbox = { _, _ in InboxPage(items: [open], nextAfterSeq: 5) }
            $0.submitSolution = { _, key in .completed(nil, key: key.value, command: .addComment) }
        }
        context.navigator.open(inboxItem: item.id)
        await context.needsYou.load()
        let row = try #require(context.needsYou.rows.first { $0.id == item.id })
        switch route {
        case .card:
            await context.needsYou.pick(number: test.number, on: row, sourceID: item.id)
        case .menu:
            let menu = CommandMenuModel(context: context)
            let entry = try #require(menu.entries.first { $0.destination == .solution(item: item.id, number: test.number) })
            #expect(entry.title == NeedsYouCopy.numbered(test.number, text: test.solutions[test.number - 1].text))
            await menu.perform(entry)
        }
        if let typed = test.typed {
            #expect(context.needsYou.solutionEditor?.id == item.id)
            context.needsYou.solutionText = typed
        }
        if context.needsYou.solutionEditor != nil { await context.needsYou.confirmSolution() }
        let sent = rig.owner.calls.filter { $0.operation == test.operation }
        try #require(sent.count == 1)
        #expect(rig.owner.calls.filter { $0.operation.method == .post }.count == 1)
        return sent[0]
    }

    @Test("the menu entry and the card button send the same operation, path, body and binding", arguments: cases)
    func menuMatchesCard(_ test: Case) async throws {
        let card = try await submitted(test, via: .card)
        let menu = try await submitted(test, via: .menu)
        #expect(menu.operation == card.operation)
        #expect(menu.path == card.path)
        #expect(menu.body == card.body)
        #expect(menu.key != nil && card.key != nil)
        let binding = try #require(menu.body?["binding"])
        #expect(binding["item_id"] == .string(Self.itemID.contractString))
        #expect(binding["revision"] == .number(3))
        #expect(binding["choice"]?.stringValue == test.solutions[test.number - 1].choice.rawValue)
        #expect(binding["shown_values"] == .object(test.solutions[test.number - 1].shownValues))
    }
}
