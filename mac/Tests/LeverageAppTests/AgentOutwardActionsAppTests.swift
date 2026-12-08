import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

/// The app half of agent outward actions (FR-210 to FR-212): the toggle on
/// Connect and Change, and the task page's condition and evidence.
@MainActor
@Suite("Agent outward actions in the app")
struct AgentOutwardActionsAppTests {
    private typealias Fixtures = AgentFixtures

    private func roster(enabled: Bool?, mayAdd: Bool? = nil) -> SeatsList {
        SeatsList(
            seats: [
                Seat(
                    id: Fixtures.builderID, name: "Claude, Personal", provider: .claude, role: .builder,
                    credentialID: Fixtures.loginID, mayAddActions: mayAdd)
            ], asOfSeq: 12, agentActionsEnabled: enabled)
    }

    private func connectOwner(enabled: Bool?) -> FakeOwnerAPI {
        let owner = Fixtures.owner(seats: roster(enabled: enabled))
        let id = UUID()
        owner.script {
            $0.connectSeat = { _, key in .completed(SeatConnected(seatID: id), key: key.value, command: .connectSeat) }
        }
        return owner
    }

    /// The presenter passes the roster's flag, as RosterView does.
    private func connectModel(_ owner: FakeOwnerAPI, enabled: Bool?) -> ConnectAgentModel {
        ConnectAgentModel(api: owner, copy: { _ in }, onConnected: {}, agentActionsEnabled: enabled == true)
    }

    private func connectBody(_ owner: FakeOwnerAPI) -> [String: JSONValue] {
        guard case .object(let fields)? = Fixtures.calls(owner, .connectSeat).last?.body else { return [:] }
        return fields
    }

    // MARK: Connect

    @Test("Connect offers no toggle and sends no may_add_actions when the roster has no flag", arguments: [nil, false] as [Bool?])
    func connectWithoutFlag(_ flag: Bool?) async {
        let owner = connectOwner(enabled: flag)
        let model = connectModel(owner, enabled: flag)
        await model.load()
        #expect(!model.offersAddActions)
        model.mayAddActions = true
        model.name = "Builder"
        await model.connect()
        #expect(!connectBody(owner).keys.contains("may_add_actions"))
    }

    @Test("Connect offers the toggle, off by default, and sends its value when the flag is true")
    func connectWithFlag() async {
        let owner = connectOwner(enabled: true)
        let model = connectModel(owner, enabled: true)
        await model.load()
        #expect(model.offersAddActions)
        #expect(!model.mayAddActions)
        model.name = "Builder"
        await model.connect()
        #expect(connectBody(owner)["may_add_actions"] == .bool(false))

        let second = connectOwner(enabled: true)
        let other = connectModel(second, enabled: true)
        await other.load()
        other.mayAddActions = true
        other.name = "Builder"
        await other.connect()
        #expect(connectBody(second)["may_add_actions"] == .bool(true))
    }

    @Test("Connect reads no roster of its own for the toggle, and offers none where the presenter passes no flag",
          arguments: [false, true])
    func connectReadsNoRoster(_ passed: Bool) async {
        let owner = connectOwner(enabled: true)
        let model = passed
            ? connectModel(owner, enabled: true) : ConnectAgentModel(api: owner, copy: { _ in }, onConnected: {})
        await model.load()
        #expect(model.offersAddActions == passed)
        #expect(Fixtures.calls(owner, .listSeats).isEmpty)
    }

    // MARK: Change

    private let login = ConnectAgentModel.CredentialChoice(
        id: AgentFixtures.loginID, provider: .claude, label: "Claude, Personal")

    private func changeOwner() -> FakeOwnerAPI {
        let owner = FakeOwnerAPI()
        owner.script { $0.changeSeat = { _, _, key in Fixtures.plain(.changeSeat, key: key) } }
        return owner
    }

    private func seat(mayAdd: Bool?) -> Seat {
        Seat(
            id: Fixtures.builderID, name: "Claude, Personal", provider: .claude, role: .builder,
            credentialID: Fixtures.loginID, mayAddActions: mayAdd)
    }

    private func changeBody(_ owner: FakeOwnerAPI) -> [String: JSONValue]? {
        guard case .object(let fields)? = Fixtures.calls(owner, .changeSeat).last?.body else { return nil }
        return fields
    }

    @Test("Change offers no toggle and never sends may_add_actions when the flag is not true", arguments: [nil, false] as [Bool?])
    func changeWithoutFlag(_ flag: Bool?) async {
        let owner = changeOwner()
        let model = ChangeAgentModel(
            api: owner, seat: seat(mayAdd: nil), credentials: [login], onChanged: {}, agentActionsEnabled: flag)
        #expect(!model.offersAddActions)
        model.mayAddActions = true
        model.name = "Renamed"
        await model.save()
        #expect(changeBody(owner) == ["name": .string("Renamed")])
    }

    @Test("Change shows the seat's current value and sends it only when it changes")
    func changeWithFlag() async {
        let owner = changeOwner()
        let model = ChangeAgentModel(
            api: owner, seat: seat(mayAdd: true), credentials: [login], onChanged: {}, agentActionsEnabled: true)
        #expect(model.offersAddActions)
        #expect(model.mayAddActions)
        #expect(model.request == nil)
        model.name = "Renamed"
        await model.save()
        #expect(changeBody(owner) == ["name": .string("Renamed")])

        let second = changeOwner()
        let other = ChangeAgentModel(
            api: second, seat: seat(mayAdd: true), credentials: [login], onChanged: {}, agentActionsEnabled: true)
        other.mayAddActions = false
        await other.save()
        #expect(changeBody(second) == ["may_add_actions": .bool(false)])
    }

    // MARK: the task page

    private let taskID = UUID(uuidString: "77777777-7777-4777-8777-777777777777")!
    private let actionID = UUID()
    private let seatID = UUID()

    private func page(_ action: Action, names: [LogName] = []) -> TaskPage {
        TaskPage(task: TaskScreenFixtures.summary(.ready, id: taskID, title: "Ship it"), actions: [action], names: names, reviewerSeatExists: true, asOfSeq: 20)
    }

    @Test("a contract sent back carries each action's id and condition, and none for an action without one")
    func contractActionsCarryIDAndCondition() {
        let first = Action(
            id: actionID, taskID: taskID, kind: .publish, description: "Publish", state: .contracted,
            condition: "CI is green", addedBySeatID: seatID)
        let page = page(first)
        #expect(page.contractActions == [ActionInput(kind: .publish, description: "Publish", id: actionID, condition: "CI is green")])
        let plain = Action(id: actionID, taskID: taskID, kind: .send, description: "Send", state: .contracted)
        let sent = self.page(plain).contractActions
        #expect(sent == [ActionInput(kind: .send, description: "Send", id: nil, condition: nil)])
        #expect(sent.first?.condition == nil)
    }

    @Test("the task page shows the condition, who added it and the builder's report")
    func taskPageRows() async {
        let action = Action(
            id: actionID, taskID: taskID, kind: .publish, description: "Publish", state: .started,
            condition: "CI is green", addedBySeatID: seatID,
            startEvidence: .init(kind: .link, value: "https://example.com/c/1"))
        let page = page(action, names: [LogName(kind: .seat, id: seatID, name: "Builder one")])
        let owner = FakeOwnerAPI()
        owner.script { $0.task = { _ in page } }
        let model = TaskPageModel(taskID: taskID, api: owner, noteRead: { _ in })
        await model.load()
        let row = model.actions.first
        #expect(row?.condition == "CI is green")
        #expect(row?.addedBy == "Builder one")
        #expect(row?.builderReport?.url == URL(string: "https://example.com/c/1"))
    }

    @Test("a note report is text, an unnamed seat is an agent, and a plain action shows none of it")
    func taskPageFallbacks() async {
        let owner = FakeOwnerAPI()
        let withNote = Action(
            id: actionID, taskID: taskID, kind: .send, description: "Send", state: .started, addedBySeatID: seatID,
            startEvidence: .init(kind: .note, value: "checked by hand"))
        let page = page(withNote)
        owner.script { $0.task = { _ in page } }
        let model = TaskPageModel(taskID: taskID, api: owner, noteRead: { _ in })
        await model.load()
        let row = model.actions.first
        #expect(row?.addedBy == "An agent")
        #expect(row?.builderReport?.value == "checked by hand")
        #expect(row?.builderReport?.url == nil)

        let plainPage = self.page(Action(id: actionID, taskID: taskID, kind: .send, description: "Send", state: .contracted))
        let other = FakeOwnerAPI()
        other.script { $0.task = { _ in plainPage } }
        let plain = TaskPageModel(taskID: taskID, api: other, noteRead: { _ in })
        await plain.load()
        #expect(plain.actions.first?.condition == nil)
        #expect(plain.actions.first?.addedBy == nil)
        #expect(plain.actions.first?.builderReport == nil)
    }

    // MARK: the contract form

    @Test("Add task reads the flag from its rules read and Edit contract from the page, with no roster read")
    func formFlag() async {
        for flag in [true, nil] as [Bool?] {
            let owner = FakeOwnerAPI()
            owner.script { $0.listRules = { RulesList(rules: [], agentActionsEnabled: flag) } }
            let add = AddTaskModel(api: owner, onSaved: {})
            #expect(!add.agentActionsEnabled)
            await add.loadRules()
            #expect(add.agentActionsEnabled == (flag == true))
            #expect(Fixtures.calls(owner, .listSeats).isEmpty)

            var read = page(Action(id: actionID, taskID: taskID, kind: .send, description: "Send", state: .contracted))
            read.agentActionsEnabled = flag
            let edit = EditContractModel(page: read, api: owner, onSaved: {})
            #expect(edit.agentActionsEnabled == (flag == true))
            #expect(Fixtures.calls(owner, .listSeats).isEmpty)
        }
    }

    @Test("a suggested contract keeps the ids of the task's marked actions, also with a changed condition")
    func suggestionCarriesIDs() async throws {
        let marked = Action(
            id: actionID, taskID: taskID, kind: .publish, description: "Publish", state: .contracted,
            position: 1, condition: "CI is green", addedBySeatID: seatID)
        let conditioned = Action(
            id: UUID(), taskID: taskID, kind: .send, description: "Send", state: .contracted,
            position: 2, condition: "After the merge")
        let plain = Action(id: UUID(), taskID: taskID, kind: .send, description: "Note", state: .contracted, position: 3)
        let read = TaskPage(
            task: TaskScreenFixtures.summary(.ready, id: taskID, title: "Ship it"), actions: [marked, conditioned, plain],
            reviewerSeatExists: true, asOfSeq: 20)
        let suggestion = CompleteContractRequest(
            title: "Ship it", details: nil, criteria: [CriterionInput(text: "It ships.")],
            actions: [
                ActionInput(kind: .publish, description: "Publish", condition: "CI and review are green"),
                ActionInput(kind: .send, description: "Send", condition: "After the merge"),
                ActionInput(kind: .send, description: "Note"),
                ActionInput(kind: .send, description: "Another")
            ], workReference: nil)
        let fields = try #require(FakeCall.json(suggestion))
        let binding = SolutionBinding(itemID: UUID(), revision: 3, choice: .editContract, shownValues: ["contract": fields])
        let owner = FakeOwnerAPI()
        owner.script { $0.editContract = { _, _, key in TaskScreenFixtures.plain(.editContract, key: key) } }
        let editor = EditContractModel(page: read, api: owner, binding: binding, onSaved: {})
        #expect(editor.draft.actions.map(\.actionID) == [actionID, conditioned.id, nil, nil])
        await editor.save()
        let sent = try #require(Fixtures.calls(owner, .editContract).first?.body?["actions"]?.arrayValue)
        #expect(sent.map { $0["id"]?.stringValue?.lowercased() } == [actionID.uuidString.lowercased(), conditioned.id.uuidString.lowercased(), nil, nil])
        #expect(sent.first?["condition"]?.stringValue == "CI and review are green")
    }

    @Test("a suggestion matches a marked action once, an exact match first, and an unmarked action with another condition not at all")
    func suggestionMatchesOnce() {
        let marked = Action(
            id: actionID, taskID: taskID, kind: .publish, description: "Publish", state: .contracted, addedBySeatID: seatID)
        let conditioned = Action(
            id: UUID(), taskID: taskID, kind: .send, description: "Send", state: .contracted, condition: "Later")
        let drafts = [
            OutwardActionDraft(kind: .publish, description: "Publish", condition: "Now"),
            OutwardActionDraft(kind: .publish, description: "Publish"),
            OutwardActionDraft(kind: .send, description: "Send", condition: "Sooner")
        ]
        #expect(EditContractModel.identified(drafts, in: [marked, conditioned]).map(\.actionID) == [nil, actionID, nil])
        #expect(EditContractModel.identified(Array(drafts.prefix(1)), in: [marked]).map(\.actionID) == [actionID])
    }

    @Test("the form marks an action an agent added and says when an edit makes it the owner's, and shows nothing for any other")
    func formMarksAgentAction() {
        let marked = Action(
            id: actionID, taskID: taskID, kind: .publish, description: "Publish", state: .contracted, addedBySeatID: seatID)
        let conditioned = Action(
            id: UUID(), taskID: taskID, kind: .send, description: "Send", state: .contracted, condition: "Later")
        var drafts = EditContractModel.identified(
            [
                OutwardActionDraft(kind: .publish, description: "Publish"),
                OutwardActionDraft(kind: .send, description: "Send", condition: "Later"),
                OutwardActionDraft(kind: .send, description: "Typed")
            ], in: [marked, conditioned])
        #expect(drafts.map { $0.agentMark?.seatID } == [seatID, nil, nil])
        #expect(drafts.map(ContractActionFields.agentNote) == [.actionAddedByAgent, nil, nil])
        drafts[0].condition = "CI is green"
        #expect(ContractActionFields.agentNote(drafts[0]) == .actionAddedByAgent)
        drafts[0].description = "Publish the post"
        #expect(drafts[0].losesAgentMark)
        #expect(ContractActionFields.agentNote(drafts[0]) == .actionBecomesOwners)
        drafts[0].description = "Publish"
        drafts[0].kind = .send
        #expect(ContractActionFields.agentNote(drafts[0]) == .actionBecomesOwners)
        drafts[0].kind = .publish
        #expect(!drafts[0].losesAgentMark)
        for note in [AddTaskCopy.actionAddedByAgent, .actionBecomesOwners] {
            #expect(note.text.contains("approval policy") && note.text.contains("orchestrator"))
        }
    }
}
