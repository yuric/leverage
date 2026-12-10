import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

@MainActor
@Suite("ConnectAgentModel")
struct ConnectAgentModelTests {
    private let newSeatID = UUID(uuidString: "99999999-9999-4999-8999-999999999999")!

    private func owner(
        logins: [CredentialWithReading]? = nil, prompt: String = Fixtures.landingText
    ) -> FakeOwnerAPI {
        let owner = Fixtures.owner(
            credentials: CredentialsList(credentials: logins ?? Fixtures.credentials().credentials, asOfSeq: 5))
        let id = newSeatID
        owner.script {
            $0.connectSeat = { _, key in
                .completed(SeatConnected(seatID: id), key: key.value, command: .connectSeat)
            }
            $0.issueLandingPrompt = { seatID, connection, key in
                Fixtures.issuedPrompt(seatID, connection: connection, key: key, text: prompt)
            }
        }
        return owner
    }

    private func makeModel(
        _ owner: FakeOwnerAPI, copy: @escaping @MainActor (String) -> Void = { _ in }, connected: Locked<Int> = Locked(0)
    ) -> ConnectAgentModel {
        ConnectAgentModel(api: owner, copy: copy, onConnected: { connected.update { $0 += 1 } })
    }

    private func body(_ owner: FakeOwnerAPI) -> [String: JSONValue] {
        guard case .object(let fields)? = Fixtures.calls(owner, .connectSeat).last?.body else { return [:] }
        return fields
    }

    // MARK: the form

    @Test("a new form runs the agent on a login, as General, auto-named with no custom settings")
    func startsEmpty() async {
        let model = makeModel(owner())
        await model.load()
        #expect(model.mode == .runOnLogin)
        #expect(model.role == .general)
        #expect(model.customName.isEmpty && model.modelName.isEmpty && model.effort.isEmpty)
        #expect(model.name == "Claude General")
        #expect(model.phase == .editing)
        #expect(model.canConnect)
    }

    @Test("the logins on offer are the added ones, the first is picked, and auto-name works immediately or with a custom name")
    func logins() async {
        let model = makeModel(owner())
        await model.load()
        #expect(model.credentials.map(\.label) == ["Claude, Personal", "Codex, Team"])
        #expect(model.credentialID == Fixtures.loginID)
        #expect(model.canConnect)
        model.name = "  "
        #expect(model.name == "Claude General")
        #expect(model.canConnect)
        model.name = "Builder one"
        #expect(model.name == "Builder one")
        #expect(model.canConnect)
    }

    @Test("with no login added, the form says so and offers to add one; it cannot be sent")
    func noLogins() async {
        let owner = owner(logins: [])
        let model = makeModel(owner)
        #expect(!model.needsLogin, "wait until Credentials confirms the list is empty")
        await model.load()
        #expect(model.credentials.isEmpty)
        #expect(model.credentialID == nil)
        model.name = "Builder one"
        #expect(!model.canConnect)
        #expect(model.needsLogin)
        #expect(AgentsCopy.noLogins.text ==
            "A Native agent runs on one of your logins. Add a login first, then connect the agent.")
        #expect(AgentsCopy.addLogin.text == "Add a login")
        await model.connect()
        #expect(Fixtures.calls(owner, .connectSeat).isEmpty)
        model.mode = .connectsOnItsOwn
        #expect(!model.needsLogin)
        #expect(model.canConnect)
        await model.connect()
        #expect(model.phase == .shown)
        #expect(body(owner)["credential_id"] == .null)
    }

    @Test("Connect offers the selected login's models in order and defaults on a provider change")
    func resetsModelForAnotherProvider() async throws {
        let sameProviderID = UUID()
        let sameProvider = Fixtures.credential(sameProviderID, name: "Second Claude", position: 3)
        let owner = owner(logins: Fixtures.credentials().credentials + [sameProvider])
        let model = makeModel(owner)
        await model.load()
        let claude = try #require(ProviderCatalog.entry(for: "claude"))
        #expect(model.modelChoices.map(\.value) == [""] + claude.models.map(\.id))
        #expect(model.modelChoices.first?.value == model.modelName)
        #expect(model.modelName.isEmpty)
        #expect(AgentsCopy.defaultModel.text == "The tool's default")
        let modelChoice = try #require(claude.models.first?.id)
        model.modelName = modelChoice
        model.credentialID = sameProviderID
        #expect(model.modelName == modelChoice)
        model.credentialID = Fixtures.secondLoginID
        #expect(model.modelName.isEmpty)
        #expect(model.chosenProvider == .codex)
        let codex = try #require(ProviderCatalog.entry(for: "codex"))
        #expect(model.modelChoices.map(\.value) == [""] + codex.models.map(\.id))
        #expect(model.modelChoices.first?.value == model.modelName)
        model.name = "Example agent"
        await model.connect()
        #expect(body(owner)["provider"] == .string("codex"))
        #expect(body(owner)["model"] == .null)
    }

    @Test("Prompt Connect sends no model from the Native form")
    func promptConnectSendsNoModel() async {
        let owner = owner()
        let model = makeModel(owner)
        await model.load()
        model.modelName = "claude-opus-5-5"
        model.effort = "high"
        model.mode = .connectsOnItsOwn
        model.name = "Example agent"
        await model.connect()
        #expect(model.phase == .shown)
        #expect(body(owner)["model"] == .null)
        #expect(body(owner)["effort"] == .null)
        #expect(model.modelChoices.isEmpty && model.effortChoices.isEmpty)
        #expect(body(owner)["permissions"] == .object(["work": .bool(true), "deliver": .bool(true), "create": .bool(true)]))
    }

    @Test("Add credential opens with the Credentials tab and can be dismissed")
    func opensAddCredential() {
        let navigator = Navigator()
        navigator.show(.agents)
        navigator.presentAddCredential()
        #expect(navigator.place == .credentials)
        #expect(navigator.isAddCredentialPresented)
        navigator.show(.agents)
        navigator.show(.credentials)
        #expect(!navigator.isAddCredentialPresented)
    }

    @Test("a Reviewer with only Gemini logins can still change the role")
    func noEligibleReviewerLogin() async {
        let gemini = Fixtures.credential(Fixtures.geminiLoginID, name: "Gemini", provider: .gemini)
        let model = makeModel(owner(logins: [gemini]))
        await model.load()
        model.name = "Example agent"
        model.role = .reviewer
        #expect(model.credentials.isEmpty)
        #expect(!model.needsLogin)
        #expect(model.chosenProvider == nil)
        #expect(model.geminiHiddenForReviewer)
        #expect(!model.canConnect)
        model.role = .general
        #expect(model.credentialID == gemini.credential.id)
        #expect(model.canConnect)
    }

    @Test("General offers Gemini and Reviewer hides it")
    func geminiNotForReviewer() async {
        let list = Fixtures.credentials().credentials + [
            Fixtures.credential(Fixtures.geminiLoginID, name: "Antigravity", provider: .gemini, position: 3)
        ]
        let model = makeModel(owner(logins: list))
        await model.load()
        #expect(model.role == .general)
        #expect(model.credentials.contains { $0.id == Fixtures.geminiLoginID })
        model.credentialID = Fixtures.geminiLoginID
        model.role = .reviewer
        #expect(model.credentials.map(\.id) == [Fixtures.loginID, Fixtures.secondLoginID])
        #expect(model.credentialID == Fixtures.loginID)
        #expect(model.geminiHiddenForReviewer)
        model.role = .builder
        #expect(!model.geminiHiddenForReviewer)
        #expect(model.credentials.count == 3)
    }

    @Test("General is offered first alongside the four dedicated roles")
    func roles() {
        #expect(ConnectAgentModel.roles == [.general, .builder, .reviewer, .planner, .orchestrator])
        #expect(ConnectAgentModel.roles.map { AgentsCopy.role($0).text } == ["General", "Builder", "Reviewer", "Planner", "Orchestrator"])
    }

    @Test("Connect use the owner's requested words")
    func connectionCopy() {
        #expect(AgentsCopy.modeRunOnLogin.text == "Native: run on my login")
        #expect(AgentsCopy.modeOwn.text == "Prompt: paste into any agent")
        #expect(AgentsCopy.stateConnectsOnItsOwn.text == "Connected by prompt.")
        #expect(AgentsCopy.landingNote.text.contains("contains the agent’s token"))
    }

    @Test("the shown landing prompt has paste instructions without the replacement confirmation")
    func shownPromptCopy() {
        #expect(AgentsCopy.landingNote.text.hasPrefix("Paste this into the agent."))
        #expect(!AgentsCopy.landingNote.text.contains("gives back its work"))
    }

    @Test("the General note covers only app-run default models on tested providers")
    func generalCoverage() async {
        let model = ConnectAgentModel(
            api: owner(), copy: { _ in }, onConnected: {},
            testedProviders: [.codex], generalTestedProviders: [.claude])
        await model.load()
        model.role = .general
        #expect(model.chosenProvider == .claude)
        #expect(!model.showsNotTestedNote)
        model.modelName = "custom-model"
        #expect(model.showsNotTestedNote)
        model.modelName = ""
        #expect(!model.showsNotTestedNote)
        model.credentialID = Fixtures.secondLoginID
        #expect(model.showsNotTestedNote)
        model.mode = .connectsOnItsOwn
        model.provider = .claude
        #expect(model.showsNotTestedNote)
        model.provider = .codex
        #expect(model.showsNotTestedNote)
    }

    // MARK: the planner and the orchestrator (RV-5)

    private let note = "Not tested for checking tasks."

    private func orchestratorModel(
        tested: [Provider], logins: [CredentialWithReading]? = nil, owner: FakeOwnerAPI? = nil
    ) async -> ConnectAgentModel {
        let model = ConnectAgentModel(
            api: owner ?? self.owner(logins: logins), copy: { _ in }, onConnected: {}, testedProviders: tested)
        await model.load()
        model.role = .orchestrator
        model.name = "Checker"
        return model
    }

    @Test("the sentence for an orchestrator the eval suite did not cover is the one RM-1 names")
    func noteSentence() {
        #expect(AgentsCopy.notTestedForChecking.text == note)
    }

    @Test("an orchestrator on a login whose provider is not in the tested list gets the note, and may still connect")
    func noteForAnUntestedProvider() async {
        let model = await orchestratorModel(tested: [.codex])
        #expect(model.chosenProvider == .claude)
        #expect(model.showsNotTestedNote)
        #expect(model.canConnect, "nothing is disabled by the note")
    }

    @Test("an orchestrator on a login whose provider is in the tested list gets no note, until it is moved off it")
    func noNoteForATestedProvider() async {
        let model = await orchestratorModel(tested: [.claude])
        #expect(!model.showsNotTestedNote)
        model.credentialID = Fixtures.secondLoginID
        #expect(model.chosenProvider == .codex)
        #expect(model.showsNotTestedNote)
        model.credentialID = Fixtures.loginID
        #expect(!model.showsNotTestedNote)
    }

    @Test("with an empty tested list every orchestrator on a login gets the note")
    func emptyList() async {
        let model = await orchestratorModel(tested: [])
        #expect(model.showsNotTestedNote)
        model.credentialID = Fixtures.secondLoginID
        #expect(model.showsNotTestedNote)
    }

    @Test("a model chosen by the owner brings the note even on a tested provider; spaces alone do not")
    func noteForAChosenModel() async {
        let model = await orchestratorModel(tested: [.claude])
        model.modelName = "   "
        #expect(!model.showsNotTestedNote)
        model.modelName = " some-model "
        #expect(model.showsNotTestedNote)
        model.modelName = ""
        #expect(!model.showsNotTestedNote)
    }

    @Test("an orchestrator that connects on its own gets the note whatever provider it names")
    func noteForConnectingOnItsOwn() async {
        let model = await orchestratorModel(tested: [.claude, .codex, .gemini, .grok])
        model.mode = .connectsOnItsOwn
        model.provider = .claude
        #expect(model.showsNotTestedNote)
        model.mode = .runOnLogin
        #expect(!model.showsNotTestedNote)
    }

    @Test("a builder, a reviewer and a planner never get the checking note")
    func noNoteForOtherRoles() async {
        let model = await orchestratorModel(tested: [])
        model.modelName = "claude-opus-5-5"
        #expect(model.showsNotTestedNote)
        for role in [SeatRole.builder, .reviewer, .planner] {
            model.role = role
            #expect(!model.showsNotTestedNote, "\(role)")
            model.mode = .connectsOnItsOwn
            #expect(!model.showsNotTestedNote, "\(role)")
            model.mode = .runOnLogin
        }
        model.role = .orchestrator
        #expect(model.showsNotTestedNote)
    }

    @Test("with no login to pick the note follows only the model and the way it connects")
    func noteWithNoLogin() async {
        let model = await orchestratorModel(tested: [], logins: [])
        #expect(model.chosenProvider == nil)
        #expect(!model.showsNotTestedNote)
        model.modelName = "claude-opus-5-5"
        #expect(model.showsNotTestedNote)
    }

    @Test("a planner and an orchestrator may pick any login, a Gemini one included, with a catalog model")
    func jobRolesPickAnyLogin() async {
        let list = Fixtures.credentials().credentials + [
            Fixtures.credential(Fixtures.geminiLoginID, name: "Antigravity", provider: .gemini, position: 3)
        ]
        for role in [SeatRole.planner, .orchestrator] {
            let owner = owner(logins: list)
            let model = await orchestratorModel(tested: [], owner: owner)
            model.role = role
            #expect(model.credentials.count == 3, "\(role)")
            #expect(!model.geminiHiddenForReviewer)
            model.credentialID = Fixtures.geminiLoginID
            model.modelName = "claude-opus-5-5"
            #expect(!model.offersEffort)
            await model.connect()
            let fields = body(owner)
            #expect(fields["role"] == .string(role.rawValue))
            #expect(fields["provider"] == .string("gemini"))
            #expect(fields["credential_id"] == .string(Fixtures.geminiLoginID.contractString))
            #expect(fields["model"] == .string("claude-opus-5-5"))
            #expect(fields["effort"] == .null)
            #expect(model.phase == .done)
        }
    }

    @Test("a reviewer is still offered no Gemini login, and moving to a job role gives it back")
    func reviewerStillHidesGemini() async {
        let list = Fixtures.credentials().credentials + [
            Fixtures.credential(Fixtures.geminiLoginID, name: "Antigravity", provider: .gemini, position: 3)
        ]
        let model = await orchestratorModel(tested: [], logins: list)
        model.role = .reviewer
        #expect(model.credentials.count == 2)
        model.role = .orchestrator
        #expect(model.credentials.count == 3)
    }

    @Test("an orchestrator that connects on its own is connected like a builder: no login, its provider, and a landing prompt")
    func orchestratorOnItsOwn() async {
        let owner = owner()
        let model = await orchestratorModel(tested: [], owner: owner)
        model.mode = .connectsOnItsOwn
        model.provider = .grok
        await model.connect()
        let fields = body(owner)
        #expect(fields["role"] == .string("orchestrator"))
        #expect(fields["credential_id"] == .null)
        #expect(fields["provider"] == .string("grok"))
        #expect(model.phase == .shown)
        #expect(model.prompt?.state == .ready(Fixtures.landingText))
    }

    @Test("Connect sends the strength chosen for an agent on a login")
    func connectWithStrongerModel() async {
        let owner = owner()
        let model = makeModel(owner)
        await model.load()
        model.name = "Builder on a login"
        model.strengthRank = 2
        await model.connect()
        #expect(body(owner)["strength_rank"] == .number(2))
    }

    @Test("Connect does not send a strength outside the three choices", arguments: [0, 4])
    func connectRejectsUnlistedStrength(_ strength: Int) async {
        let owner = owner()
        let model = makeModel(owner)
        model.mode = .connectsOnItsOwn
        model.name = "Example agent"
        model.strengthRank = strength
        #expect(!model.canConnect)
        await model.connect()
        #expect(Fixtures.calls(owner, .connectSeat).isEmpty)
    }

    @Test("prompt connect issues the chosen connection and copies the full text",
          arguments: LandingPromptConnection.allCases)
    func connectUsing(_ connection: LandingPromptConnection) async {
        let owner = owner()
        let board = Fixtures.pasteboard()
        let model = makeModel(owner, copy: board.copy)
        model.mode = .connectsOnItsOwn
        model.connection = connection
        model.role = .reviewer
        model.name = "Independent reviewer"
        model.strengthRank = 3
        await model.connect()
        let calls = owner.calls.filter { [.connectSeat, .issueLandingPrompt].contains($0.operation) }
        #expect(calls.map(\.operation) == [.connectSeat, .issueLandingPrompt])
        #expect(calls.last?.path["id"] == newSeatID.contractString)
        #expect(calls.last?.body == .object(["connection": .string(connection.rawValue)]))
        #expect(body(owner)["strength_rank"] == .number(3))
        #expect(model.prompt?.state == .ready(Fixtures.landingText))
        #expect(board.copied.value.isEmpty)
        model.prompt?.copyPrompt()
        #expect(board.copied.value == [Fixtures.landingText])
        model.finish()
        #expect(model.prompt == nil)
    }

    @Test("a landing prompt for the wrong connection or seat is rejected", arguments: [true, false])
    func rejectsWrongPrompt(wrongSeat: Bool) async {
        let owner = owner()
        owner.script {
            $0.issueLandingPrompt = { seatID, connection, key in
                Fixtures.issuedPrompt(
                    wrongSeat ? Fixtures.ownID : seatID,
                    connection: wrongSeat ? connection : .http, key: key)
            }
        }
        let model = makeModel(owner)
        model.mode = .connectsOnItsOwn
        model.connection = .mcp
        model.name = "Independent builder"
        await model.connect()
        #expect(model.prompt?.state == .failed(ShellCopy.somethingWentWrong.text))
    }

    @Test("Done waits while the landing prompt is loading: closing then would drop the only answer with the token")
    func doneWaitsForPrompt() async throws {
        let owner = owner()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        owner.script {
            $0.issueLandingPrompt = { seatID, connection, key in
                for await _ in gate {}
                return Fixtures.issuedPrompt(seatID, connection: connection, key: key)
            }
        }
        let model = makeModel(owner)
        model.mode = .connectsOnItsOwn
        model.name = "Independent builder"
        #expect(model.canFinish)
        let connecting = Task { await model.connect() }
        try #require(await ShellFixtures.eventually { model.prompt?.state == .loading })
        #expect(model.phase == .shown)
        #expect(!model.canFinish)
        release.finish()
        await connecting.value
        #expect(model.prompt?.state == .ready(Fixtures.landingText))
        #expect(model.canFinish)
    }

    @Test("Done stays open after a failed landing prompt and for an agent the app runs", arguments: [true, false])
    func doneAfterFailureOrLogin(prompt: Bool) async {
        let owner = owner()
        owner.script {
            $0.issueLandingPrompt = { seatID, _, key in Fixtures.issuedPrompt(seatID, connection: .http, key: key) }
        }
        let model = makeModel(owner)
        if prompt {
            model.mode = .connectsOnItsOwn
            model.connection = .mcp
        } else {
            await model.load()
        }
        model.name = "Builder one"
        await model.connect()
        #expect(model.phase == (prompt ? .shown : .done))
        if prompt { #expect(model.prompt?.state == .failed(ShellCopy.somethingWentWrong.text)) }
        #expect(model.canFinish)
    }

    // MARK: a seat the app runs

    @Test("connecting on a login sends role, name, the login and its provider; model and effort are null when empty")
    func connectOnLogin() async {
        let owner = owner()
        let connected = Locked(0)
        let model = makeModel(owner, connected: connected)
        await model.load()
        model.role = .builder
        model.name = " Builder one "
        model.credentialID = Fixtures.secondLoginID
        await model.connect()
        let fields = body(owner)
        #expect(fields["name"] == .string("Builder one"))
        #expect(fields["role"] == .string("builder"))
        #expect(fields["provider"] == .string("codex"))
        #expect(fields["credential_id"] == .string(Fixtures.secondLoginID.contractString))
        #expect(fields["model"] == .null)
        #expect(fields["effort"] == .null)
        #expect(fields["strength_rank"] == .number(1))
        #expect(model.phase == .done)
        #expect(model.prompt == nil)
        #expect(connected.value == 1)
    }

    @Test("the selected model and effort are sent exactly as the catalog names them")
    func modelAndEffort() async {
        let owner = owner()
        let model = makeModel(owner)
        await model.load()
        model.name = "Reviewer one"
        model.role = .reviewer
        model.modelName = "claude-opus-5-5"
        model.effort = "high"
        await model.connect()
        let fields = body(owner)
        #expect(fields["role"] == .string("reviewer"))
        #expect(fields["model"] == .string("claude-opus-5-5"))
        #expect(fields["effort"] == .string("high"))
    }

    @Test("Effort is offered only for a tool that takes one, and is never sent for one that does not")
    func effortOnlyWhereTaken() async {
        let owner = owner()
        let model = makeModel(owner)
        await model.load()
        model.name = "Builder one"
        #expect(!model.offersEffort, "the tool's default model has no explicit effort")
        model.modelName = "claude-opus-5-5"
        #expect(model.offersEffort)
        model.credentialID = Fixtures.secondLoginID
        model.modelName = "gpt-6.2-astra"
        #expect(!model.offersEffort, "Codex is given no effort")
        model.effort = "high"
        await model.connect()
        #expect(body(owner)["effort"] == .null)

        let own = makeModel(FakeOwnerAPI())
        own.mode = .connectsOnItsOwn
        own.provider = .grok
        #expect(!own.offersEffort)
        own.provider = .gemini
        #expect(!own.offersEffort)
        #expect(AgentSettingChoice.efforts(provider: .gemini, model: "gemini-4-neon").isEmpty)
        #expect(AgentSettingChoice.efforts(provider: .grok, model: "grok-4.7").isEmpty)
    }

    @Test("a seat the app runs asks for no landing prompt")
    func noPromptForLogin() async {
        let owner = owner()
        let model = makeModel(owner)
        await model.load()
        model.name = "Builder one"
        await model.connect()
        #expect(Fixtures.calls(owner, .issueLandingPrompt).isEmpty)
        #expect(model.prompt == nil)
    }

    // MARK: a seat that connects on its own

    private func connectOnItsOwn(_ owner: FakeOwnerAPI, copy: @escaping @MainActor (String) -> Void = { _ in }) async -> ConnectAgentModel {
        let model = makeModel(owner, copy: copy)
        await model.load()
        model.mode = .connectsOnItsOwn
        model.name = "Helper agent"
        model.provider = .grok
        await model.connect()
        return model
    }

    @Test("connecting by prompt sends the chosen provider, role and no credential")
    func connectOwn() async {
        let owner = owner()
        let model = await connectOnItsOwn(owner)
        let fields = body(owner)
        #expect(fields["credential_id"] == .null)
        #expect(fields["provider"] == .string("grok"))
        #expect(fields["role"] == .string("general"))
        #expect(model.phase == .shown)
        #expect(model.prompt?.state == .ready(Fixtures.landingText))
    }

    @Test("a missing key or a second token-shaped string makes a prompt uncopyable",
          arguments: [false, true])
    func refusesUnusableText(containsSecondToken: Bool) async {
        let board = Fixtures.pasteboard()
        let text = containsSecondToken ? Fixtures.landingText + " " + Fixtures.madeUpToken + "-other" : "Read your rules first."
        let model = await connectOnItsOwn(owner(prompt: text), copy: board.copy)
        #expect(model.prompt?.state == .failed(ShellCopy.somethingWentWrong.text))
        model.prompt?.copyPrompt()
        #expect(board.copied.value.isEmpty)
    }

    @Test("retry after a lost response keeps the key, then an answered repeat issues again with a fresh key")
    func repeatedAnswer() async {
        let owner = owner()
        let attempts = Locked(0)
        owner.script {
            $0.issueLandingPrompt = { seatID, connection, key in
                switch attempts.update({ $0 += 1; return $0 }) {
                case 1: throw URLError(.timedOut)
                case 2:
                    return .completed(.repeated(LandingPromptIssuedRepeated(seatID: seatID, connection: connection)),
                                      key: key.value, command: .issueLandingPrompt)
                default: return Fixtures.issuedPrompt(seatID, connection: connection, key: key)
                }
            }
        }
        let model = await connectOnItsOwn(owner)
        #expect(model.prompt?.state == .failed(ShellCopy.cannotReach.text))
        await model.prompt?.issue()
        let keys = Fixtures.calls(owner, .issueLandingPrompt).compactMap(\.key)
        #expect(keys.count == 3)
        #expect(Set(keys).count == 2)
        #expect(keys.prefix(2).first == keys.prefix(2).last)
        #expect(Fixtures.calls(owner, .connectSeat).count == 1)
        #expect(model.prompt?.state == .ready(Fixtures.landingText))
    }

    @Test("closing a shown prompt clears its text and prevents copying from an old reference")
    func finishForgets() async throws {
        let board = Fixtures.pasteboard()
        let model = await connectOnItsOwn(owner(), copy: board.copy)
        let prompt = try #require(model.prompt)
        #expect(prompt.state == .ready(Fixtures.landingText))
        model.finish()
        #expect(model.prompt == nil)
        #expect(prompt.state == .none)
        prompt.copyPrompt()
        #expect(board.copied.value.isEmpty)
    }

    @Test("prompt state diagnostics never print its text or token")
    func neverPrintsToken() async {
        let model = await connectOnItsOwn(owner())
        #expect(model.prompt?.state == .ready(Fixtures.landingText))
        let description = String(reflecting: model.prompt?.state)
        #expect(!description.contains(Fixtures.madeUpToken))
        #expect(!description.contains(Fixtures.landingText))
    }

    // MARK: keys, refusals, failures

    @Test("pressing Connect again after the network failed sends the same command under the same key")
    func sameKeyOnRetry() async {
        let owner = owner()
        let attempts = Locked(0)
        let id = newSeatID
        owner.script {
            $0.connectSeat = { _, key in
                if attempts.update({ $0 += 1; return $0 }) == 1 { throw URLError(.networkConnectionLost) }
                return .completed(SeatConnected(seatID: id), key: key.value, command: .connectSeat)
            }
        }
        let model = makeModel(owner)
        await model.load()
        model.name = "Builder one"
        await model.connect()
        #expect(model.failure == ShellCopy.cannotReach.text)
        #expect(model.phase == .editing)
        await model.connect()
        let keys = Fixtures.calls(owner, .connectSeat).map(\.key)
        #expect(keys.count == 2 && keys[0] == keys[1])
        #expect(model.phase == .done)
    }

    @Test("changing the form drops the key, because the server refuses one key with two bodies")
    func newKeyWhenChanged() async {
        let owner = owner()
        owner.script { $0.connectSeat = { _, _ in throw URLError(.timedOut) } }
        let model = makeModel(owner)
        await model.load()
        model.name = "Builder one"
        await model.connect()
        model.name = "Builder two"
        await model.connect()
        let keys = Fixtures.calls(owner, .connectSeat).map(\.key)
        #expect(keys.count == 2 && keys[0] != keys[1])
    }

    @Test("a name already used is refused under the name field with a plain line")
    func duplicateName() async {
        let owner = owner()
        let refusal = Refusal(code: .duplicateName, ruleID: nil, reason: nil)
        owner.script { $0.connectSeat = { _, key in .refused(refusal, key: key.value, command: .connectSeat) } }
        let model = makeModel(owner)
        await model.load()
        model.name = "Builder one"
        await model.connect()
        #expect(model.nameLine == ShellCopy.refusalDuplicateName.text)
        #expect(model.failure == nil)
        #expect(model.phase == .editing)
        model.name = "Builder two"
        #expect(model.nameLine == nil)
    }

    @Test("any other refusal shows the sentence for its code")
    func otherRefusal() async {
        let owner = owner()
        let refusal = Refusal(code: .forbidden, ruleID: nil, reason: "never shown")
        owner.script { $0.connectSeat = { _, key in .refused(refusal, key: key.value, command: .connectSeat) } }
        let model = makeModel(owner)
        await model.load()
        model.name = "Builder one"
        await model.connect()
        #expect(model.failure == ShellCopy.refusalForbidden.text)
    }

    @Test("a form still loading logins sends nothing, and a second press while one is in flight sends nothing")
    func guards() async throws {
        let owner = owner()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let started = Locked(false)
        owner.script {
            $0.connectSeat = { _, key in
                started.value = true
                for await _ in gate {}
                return .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat)
            }
        }
        let model = makeModel(owner)
        await model.connect()
        #expect(Fixtures.calls(owner, .connectSeat).isEmpty)

        await model.load()
        let first = Task { await model.connect() }
        try #require(await ShellFixtures.eventually { started.value })
        #expect(!model.canConnect)
        await model.connect()
        release.finish()
        await first.value
        #expect(Fixtures.calls(owner, .connectSeat).count == 1)
    }

    @Test("a 401 leaves the form with the signed-out sentence")
    func signedOut() async {
        let owner = owner()
        owner.script { $0.connectSeat = { _, _ in throw ShellFixtures.unauthenticated() } }
        let model = makeModel(owner)
        await model.load()
        model.name = "Builder one"
        await model.connect()
        #expect(model.failure == ShellCopy.transportUnauthenticated.text)
    }

    @Test("the credentials that cannot be read leave the form open with the sentence")
    func credentialsFail() async {
        let owner = owner()
        owner.script { $0.credentials = { throw URLError(.cannotConnectToHost) } }
        let model = makeModel(owner)
        await model.load()
        #expect(model.failure == ShellCopy.cannotReach.text)
        #expect(model.credentials.isEmpty)
        #expect(!model.needsLogin)
        model.mode = .connectsOnItsOwn
        model.name = "Example agent"
        #expect(model.failure == nil)
        #expect(model.canConnect)
        model.mode = .runOnLogin
        #expect(model.failure == ShellCopy.cannotReach.text)
        #expect(!model.canConnect)
    }

    @Test("retrying a failed Native login read shows loading and restores the form")
    func retriesCredentials() async {
        let owner = owner()
        owner.script { $0.credentials = { throw URLError(.cannotConnectToHost) } }
        let model = makeModel(owner)
        model.name = "Example agent"
        await model.load()
        #expect(model.loginRead == .failed(ShellCopy.cannotReach.text))
        #expect(!model.canConnect)

        let observed = Locked<ConnectAgentModel.LoginRead?>(nil)
        let credentials = Fixtures.credentials()
        owner.script {
            $0.credentials = { [weak model] in
                observed.value = await model?.loginRead
                return credentials
            }
        }
        await model.load()

        #expect(observed.value == .loading)
        #expect(model.loginRead == .loaded)
        #expect(model.failure == nil)
        #expect(model.canConnect)
    }

    // MARK: the preferred login of setup

    @Test("a preferred login is picked and named after its label when the name is empty")
    func preferredLogin() async {
        let model = ConnectAgentModel(
            api: owner(), copy: { _ in }, onConnected: {}, preferredLoginID: Fixtures.secondLoginID)
        await model.load()
        #expect(model.credentialID == Fixtures.secondLoginID)
        #expect(model.name == "Codex, Team")
        #expect(model.canConnect)
    }

    @Test("a preferred name is filled in with the preferred login instead of its label")
    func preferredName() async {
        let model = ConnectAgentModel(
            api: owner(), copy: { _ in }, onConnected: {}, preferredLoginID: Fixtures.secondLoginID,
            preferredName: "Codex, Team 2")
        await model.load()
        #expect(model.credentialID == Fixtures.secondLoginID)
        #expect(model.name == "Codex, Team 2")
    }

    @Test("a preferred login never replaces a name the owner already typed, and is applied once")
    func preferredLoginKeepsTypedName() async {
        let model = ConnectAgentModel(
            api: owner(), copy: { _ in }, onConnected: {}, preferredLoginID: Fixtures.secondLoginID)
        model.name = "Reviewer one"
        await model.load()
        #expect(model.credentialID == Fixtures.secondLoginID)
        #expect(model.name == "Reviewer one")
        model.credentialID = Fixtures.loginID
        await model.load()
        #expect(model.credentialID == Fixtures.loginID)
    }

    @Test("a preferred login that is not in the list changes nothing")
    func preferredLoginMissing() async {
        let model = ConnectAgentModel(api: owner(), copy: { _ in }, onConnected: {}, preferredLoginID: UUID())
        await model.load()
        #expect(model.credentialID == Fixtures.loginID)
        #expect(model.name == "Claude General")
    }

    @Test("without a preferred login the form opens on the first login with its auto-name")
    func noPreferredLogin() async {
        let model = ConnectAgentModel(api: owner(), copy: { _ in }, onConnected: {}, preferredLoginID: nil)
        await model.load()
        #expect(model.credentialID == Fixtures.loginID)
        #expect(model.name == "Claude General")
        #expect(model.canConnect)
    }

    // MARK: the screen

    @Test("the Connect sheet draws in each of its states, light and dark")
    func renders() async {
        let editing = makeModel(owner())
        await editing.load()
        #expect(Fixtures.draws(ConnectAgentForm(model: editing, cancel: {}, addLogin: {}), width: 480, height: 640))
        editing.mode = .connectsOnItsOwn
        #expect(Fixtures.draws(ConnectAgentForm(model: editing, cancel: {}, addLogin: {}).environment(\.colorScheme, .dark), width: 480, height: 640))
        let shown = await connectOnItsOwn(owner())
        #expect(Fixtures.draws(ConnectAgentForm(model: shown, cancel: {}, addLogin: {}), width: 480, height: 640))
        let none = makeModel(owner(logins: []))
        await none.load()
        #expect(Fixtures.draws(ConnectAgentForm(model: none, cancel: {}, addLogin: {}), width: 480, height: 640))
        let checker = await orchestratorModel(tested: [])
        #expect(checker.showsNotTestedNote)
        #expect(Fixtures.draws(ConnectAgentForm(model: checker, cancel: {}, addLogin: {}), width: 480, height: 640))
    }
}

extension ConnectAgentModelTests {
    @Test("Connect offers catalog efforts only for a Native model and sends the three permissions")
    func modelChoicesAndPermissions() async throws {
        let owner = owner()
        let model = makeModel(owner)
        await model.load()
        let claude = try #require(ModelCatalog.entry(for: .claude))
        let first = try #require(claude.models.first { $0.efforts?.values.isEmpty == false })
        #expect(model.modelChoices.map(\.value) == [""] + claude.models.map(\.id))
        #expect(!model.offersEffort)
        model.modelName = first.id
        #expect(model.effortChoices.map(\.value) == [""] + claude.efforts(for: first.id))
        model.effort = try #require(claude.efforts(for: first.id).first)
        model.modelName = ""
        #expect(model.effort == "")
        #expect(!model.offersEffort)
        #expect(model.permissions == SeatPermissions())
        model.permissions.deliver = false
        model.name = "Example"
        await model.connect()
        #expect(body(owner)["permissions"] == .object(["work": .bool(true), "deliver": .bool(false), "create": .bool(true)]))
    }

    @Test("The settings picker is shared by Connect and Change; only the name is typed")
    func settingsUsePickers() throws {
        let agents = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/LeverageApp/Agents")
        for name in ["ConnectAgentSheet.swift", "ChangeAgentSheet.swift"] {
            let code = LiteralScanner.code(of: try String(contentsOf: agents.appending(path: name), encoding: .utf8))
            #expect(code.components(separatedBy: "TextField(").count == 2)
            #expect(code.contains("AgentModelPicker(label: AgentsCopy.modelLabel.text"))
            #expect(code.contains("AgentModelPicker(label: AgentsCopy.effortLabel.text"))
        }
        let picker = LiteralScanner.code(of: try String(
            contentsOf: agents.appending(path: "AgentModelPicker.swift"), encoding: .utf8))
        #expect(picker.contains(".pickerStyle(.menu)"))
        #expect(!picker.contains("TextField("))
    }

    @Test("The Credentials read leaves the selected login's version available to Connect")
    func readsToolVersion() async {
        let login = Fixtures.credential(Fixtures.loginID, name: "Personal", toolVersion: "Claude Code 2.9.0")
        let model = makeModel(owner(logins: [login]))
        await model.load()
        #expect(model.credentials.first?.toolVersion == "Claude Code 2.9.0")
    }

    @Test("A model requiring a newer tool is listed with the exact requirement")
    func newerToolChoice() {
        let model = ModelCatalog.providers[0].models[0]
        let choice = AgentSettingChoice.model(model.id, provider: .claude, minimum: "2.10.0", installed: "Claude Code 2.9.0")
        #expect(choice.enabled == false)
        #expect(choice.label == "\(model.id) (needs Claude Code 2.10.0 or newer)")
        #expect(AgentSettingChoice.model(model.id, provider: .claude, minimum: "2.10.0", installed: "2.10.0").enabled)
        #expect(AgentSettingChoice.model(model.id, provider: .claude, minimum: "2.10.0", installed: nil).enabled)
    }
}

extension ConnectAgentModelTests {
    private func boardOwner(projects: [Project]) -> FakeOwnerAPI {
        let owner = owner()
        owner.script { $0.listProjects = { ProjectsList(projects: projects) } }
        return owner
    }

    /// `offered` stands for the roster read's `board_read_offered`, which the sheet passes in.
    private func boardModel(_ owner: FakeOwnerAPI, offered: Bool) -> ConnectAgentModel {
        ConnectAgentModel(api: owner, copy: { _ in }, onConnected: {}, boardReadOffered: offered)
    }

    @Test("Connect shows no board read and sends no board_read key while the server does not offer it")
    func boardReadNotOffered() async throws {
        let owner = boardOwner(projects: [Project(id: UUID(), name: "Invoices", goal: "", briefVersion: 0)])
        let model = boardModel(owner, offered: false)
        await model.load()
        #expect(!model.boardReadOffered && model.boardProjects.isEmpty)
        model.boardRead = BoardReadPermission(on: true, projectIDs: [UUID()])
        model.name = "Example"
        await model.connect()
        #expect(body(owner)["board_read"] == nil)
        #expect(Fixtures.calls(owner, .listProjects).isEmpty)
    }

    @Test("Connect offers the board read off by default, names the projects and sends the chosen set")
    func boardReadOffered() async throws {
        let invoices = Project(id: UUID(), name: "Invoices", goal: "", briefVersion: 0)
        let owner = boardOwner(projects: [invoices])
        let model = boardModel(owner, offered: true)
        await model.load()
        #expect(model.boardReadOffered)
        #expect(model.boardProjects.map(\.name) == ["Invoices"])
        #expect(model.boardRead == BoardReadPermission(on: false, projectIDs: []))
        model.name = "Example"
        model.boardRead = BoardReadPermission(on: true, projectIDs: [invoices.id])
        await model.connect()
        #expect(body(owner)["board_read"] == .object([
            "on": .bool(true), "project_ids": .array([.string(invoices.id.uuidString.lowercased())]),
        ]))
    }

    @Test("Connect with the board read offered but off sends no board_read key")
    func boardReadOffOmitted() async throws {
        let owner = boardOwner(projects: [])
        let model = boardModel(owner, offered: true)
        await model.load()
        model.name = "Example"
        await model.connect()
        #expect(body(owner)["board_read"] == nil)
    }
}
