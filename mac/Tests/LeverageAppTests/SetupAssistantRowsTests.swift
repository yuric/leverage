import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// OB-13, OB-14, OB-15 and OB-17 of docs/onboarding/PRD.md, where the
/// assistant's model tests next to them prove only part of the row.
@MainActor
@Suite("Setup assistant rows")
struct SetupAssistantRowsTests {
    private let tokenID = UUID(uuidString: "99999999-9999-4999-8999-999999999999")!

    private func token(model: String? = "example/model") -> CredentialWithReading {
        CredentialWithReading(credential: Credential(
            id: tokenID, kind: .apiToken, provider: .openrouter, name: "Spare", position: 3, model: model,
            runSpendCeiling: "2.00"))
    }

    private func credentials(_ extra: [CredentialWithReading]) -> CredentialsList {
        CredentialsList(credentials: SetupFixtures.twoLogins.credentials + extra, asOfSeq: 3)
    }

    // MARK: OB-15

    @Test("OB-15 an API token that carries out work has its own General row, switched on, named after it")
    func tokenRow() async throws {
        let rig = await AssistantRig.make(
            credentials: credentials([token()]), seats: SetupFixtures.twoAgents, choice: .started)
        rig.model.back()
        #expect(rig.model.screen == .agents)
        #expect(rig.model.agentRows.count == 3, "one row for each login, and one for the token")
        let row = try #require(rig.model.agentRows.last)
        #expect(row.credential.id == tokenID)
        #expect(row.credential.label == "\(ProviderNames.name(.openrouter)), Spare")
        #expect(row.credential.tokenModel == "example/model")
        #expect(row.isOn)
        #expect(!row.isConnected)
        #expect(rig.model.agentRows.prefix(2).map(\.isConnected) == [true, true], "a login that has an agent is shown as connected")
    }

    @Test("OB-15 an API token with no model carries out nothing and gets no row")
    func tokenWithoutModelHasNoRow() async {
        let rig = await AssistantRig.make(
            credentials: credentials([token(model: nil)]), seats: SetupFixtures.twoAgents, choice: .started)
        rig.model.back()
        #expect(rig.model.agentRows.count == 2)
    }

    @Test("OB-15 Start agents connects the token's General agent on the app, with its model, and sends no separate start")
    func startAgentsConnectsTheTokenAgent() async {
        let rig = await AssistantRig.make(
            credentials: credentials([token()]), seats: SetupFixtures.twoAgents, choice: .started)
        rig.model.back()
        rig.owner.script {
            $0.connectSeat = { _, key in .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat) }
        }
        await rig.model.startAgents()
        let bodies = Fixtures.calls(rig.owner, .connectSeat).compactMap { call -> [String: JSONValue]? in
            if case .object(let fields)? = call.body { fields } else { nil }
        }
        #expect(bodies.count == 1, "the two logins already have agents")
        #expect(bodies.first?["name"] == .string("\(ProviderNames.name(.openrouter)), Spare"))
        #expect(bodies.first?["role"] == .string("general"))
        #expect(bodies.first?["provider"] == .string("openrouter"))
        #expect(bodies.first?["model"] == .string("example/model"))
        #expect(bodies.first?["credential_id"] == .string(tokenID.contractString))
        // Connecting an agent the app runs starts it on the server (credential_id is
        // what asks for that), so the app sends no separate start.
        #expect(Fixtures.calls(rig.owner, .startSeat).isEmpty)
        #expect(rig.model.agentRows.map(\.isConnected) == [true, true, true])
    }

    @Test("OB-15 a login with no agent is connected by the same request: the app runs it, which is what starts it")
    func loginConnectionAsksTheServerToStartIt() async {
        let rig = await AssistantRig.twoLogins()
        rig.owner.script {
            $0.connectSeat = { _, key in .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat) }
        }
        await rig.model.startAgents()
        let ids = Fixtures.calls(rig.owner, .connectSeat).compactMap { $0.body?["credential_id"]?.stringValue }
        #expect(ids == [Fixtures.loginID.contractString, Fixtures.secondLoginID.contractString])
        #expect(Fixtures.calls(rig.owner, .startSeat).isEmpty)
    }

    // MARK: OB-17

    @Test("OB-17 the three starters each have a category, a time, one sentence and the list they are done when")
    func startersAreComplete() {
        #expect(StarterTask.all.map(\.title.text) == ["Pocket to-do", "Glass portfolio", "Downloads tidy-up"])
        #expect(StarterTask.all.map(\.category.text) == ["Apps", "Websites", "Automations"])
        for starter in StarterTask.all {
            #expect(!starter.time.text.isEmpty, "\(starter.kind)")
            #expect(!starter.pitch.text.isEmpty, "\(starter.kind)")
            #expect(starter.doneWhen.count == 3, "\(starter.kind)")
            #expect(starter.doneWhen.allSatisfy { !$0.text.isEmpty }, "\(starter.kind)")
            #expect(!starter.prompt.isEmpty, "\(starter.kind)")
        }
    }

    @Test("OB-17 sending the Downloads tidy-up starter adds it with its prompt and its list, and the review as the last criterion")
    func sendsDownloadsTidyUp() async throws {
        let rig = await AssistantRig.make(
            credentials: SetupFixtures.twoLogins, seats: SetupFixtures.twoAgents, choice: .started)
        let taskID = UUID()
        rig.owner.script {
            $0.addTask = { _, key in .completed(TaskCreatedResult(taskID: taskID), key: key.value, command: .addTask) }
            $0.completeContract = { _, _, key in Fixtures.plain(.completeContract, key: key) }
        }
        rig.model.choose(.tidy)
        #expect(rig.model.canSend)
        await rig.model.send()
        let add = try #require(Fixtures.calls(rig.owner, .addTask).first?.body)
        #expect(add["title"] == .string("Downloads tidy-up"))
        #expect(add["details"] == .string(StarterTask.tidy.prompt))
        let complete = try #require(Fixtures.calls(rig.owner, .completeContract).first)
        #expect(complete.path["id"] == taskID.contractString)
        #expect(complete.body?["criteria"]?.arrayValue?.compactMap { $0["text"]?.stringValue } == [
            "It shows the plan before it moves anything", "Nothing is deleted",
            "Running it a second time changes nothing", AddTaskCopy.reviewCriterion.text,
        ])
        #expect(rig.setup.sentTaskTitle == "Downloads tidy-up")
        #expect(rig.setup.presentation == .none)
    }

    // MARK: the words of OB-13 and OB-14

    @Test("OB-13 the second login asks for a different provider and says why; a provider already added says so")
    func secondLoginWords() {
        #expect(SetupAssistantCopy.secondLoginTitle.text == "Add a second login, from a different provider")
        #expect(SetupAssistantCopy.secondLoginBody.text
            == "An agent from another provider reviews the work before it counts as done. With one provider, finished work waits with nobody to review it.")
        #expect(SetupAssistantCopy.alreadyAdded.text == "Already added")
    }

    @Test("OB-14 one subscription says finished work waits in Needs you until a second provider or the review rule off, and offers Continue with one")
    func oneSubscriptionWords() {
        #expect(SetupAssistantCopy.oneSubscription.text == "I only have one subscription")
        #expect(SetupAssistantCopy.oneSubscriptionNote.text
            == "You can continue with one. Finished work will wait in Needs you until a second provider is added, or until you turn the review rule off in Rules.")
        #expect(SetupAssistantCopy.continueWithOne.text == "Continue with one")
    }
}
