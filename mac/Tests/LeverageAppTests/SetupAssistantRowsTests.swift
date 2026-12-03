import AppKit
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

    /// A model the catalog offers for the token's provider, as the server checks it.
    private let catalogModel = ModelCatalog.tokenEntry(for: .openrouter)?.models.first?.id ?? ""

    private static let verifiedAt = Date(timeIntervalSince1970: 1_780_000_000)

    /// A verified token; `model` is passed as given, so nil stays nil as it does in a database
    /// written before tokens had a model.
    private func token(model: String?) -> CredentialWithReading {
        CredentialWithReading(credential: Credential(
            id: tokenID, kind: .apiToken, provider: .openrouter, name: "Spare", position: 3,
            model: model, lastVerifiedAt: Self.verifiedAt, runSpendCeiling: "2.00"))
    }

    /// The Claude and Codex logins of `SetupFixtures.twoLogins`, verified, as the server requires
    /// before it connects an agent to them.
    private static let verifiedLogins = CredentialsList(
        credentials: [
            Fixtures.credential(Fixtures.loginID, name: "Personal", provider: .claude, lastVerifiedAt: verifiedAt, position: 1),
            Fixtures.credential(
                Fixtures.secondLoginID, name: "Team", provider: .codex, lastVerifiedAt: verifiedAt, position: 2),
        ], asOfSeq: 11)

    /// Connect the way the server answers (connect_seat.rb): the credential must exist, be verified,
    /// share the request's provider, a token needs a ceiling and its own catalog model, and a login's
    /// model and effort are the tool's default or the catalog's.
    private func strictConnect(_ owner: FakeOwnerAPI, credentials: [CredentialWithReading]) {
        owner.script {
            $0.connectSeat = { body, key in
                let refusal = Refusal(code: .forbidden, ruleID: nil, reason: nil)
                guard let id = body.credentialID, let found = credentials.first(where: { $0.credential.id == id })?.credential,
                      found.lastVerifiedAt != nil, body.provider == found.provider
                else { return .refused(refusal, key: key.value, command: .connectSeat) }
                if found.kind == .apiToken {
                    guard let ceiling = found.runSpendCeiling, !ceiling.isEmpty, let model = body.model,
                          ModelCatalog.tokenEntry(for: found.provider)?.model(model) != nil, model == found.model
                    else { return .refused(refusal, key: key.value, command: .connectSeat) }
                } else {
                    // A login's model and effort are empty (the tool's default) or the catalog's.
                    let model = body.model ?? "", effort = body.effort ?? ""
                    let entry = ModelCatalog.entry(for: found.provider)
                    guard model.isEmpty || entry?.model(model) != nil,
                          effort.isEmpty || (!model.isEmpty && entry?.efforts(for: model).contains(effort) == true)
                    else { return .refused(refusal, key: key.value, command: .connectSeat) }
                }
                return .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat)
            }
        }
    }

    private func credentials(_ extra: [CredentialWithReading]) -> CredentialsList {
        CredentialsList(credentials: Self.verifiedLogins.credentials + extra, asOfSeq: 3)
    }

    // MARK: OB-15

    @Test("OB-15 an API token that carries out work has its own General row, switched on, named after it")
    func tokenRow() async throws {
        let rig = await AssistantRig.make(
            credentials: credentials([token(model: catalogModel)]), seats: SetupFixtures.twoAgents, choice: .started)
        rig.model.back()
        #expect(rig.model.screen == .agents)
        #expect(rig.model.agentRows.count == 3, "one row for each login, and one for the token")
        let row = try #require(rig.model.agentRows.last)
        #expect(row.credential.id == tokenID)
        #expect(row.credential.label == "\(ProviderNames.name(.openrouter)), Spare")
        #expect(row.credential.tokenModel == catalogModel)
        #expect(row.isOn)
        #expect(!row.isConnected)
        #expect(rig.model.agentRows.prefix(2).map(\.isConnected) == [true, true], "a login that has an agent is shown as connected")
    }

    @Test("OB-15 an API token with no model carries out nothing and gets no row", arguments: [nil, ""] as [String?])
    func tokenWithoutModelHasNoRow(model: String?) async {
        let rig = await AssistantRig.make(
            credentials: credentials([token(model: model)]), seats: SetupFixtures.twoAgents, choice: .started)
        rig.model.back()
        #expect(rig.model.screen == .agents)
        #expect(rig.model.agentRows.map(\.credential.id) == [Fixtures.loginID, Fixtures.secondLoginID])
    }

    @Test("OB-15 Start agents connects the token's General agent on the app, with its model, and sends no separate start")
    func startAgentsConnectsTheTokenAgent() async {
        let served = credentials([token(model: catalogModel)])
        let rig = await AssistantRig.make(credentials: served, seats: SetupFixtures.twoAgents, choice: .started)
        rig.model.back()
        strictConnect(rig.owner, credentials: served.credentials)
        await rig.model.startAgents()
        #expect(rig.model.agentFailure == nil, "the server's checks pass: a verified token and a catalog model")
        let bodies = Fixtures.calls(rig.owner, .connectSeat).compactMap { call -> [String: JSONValue]? in
            if case .object(let fields)? = call.body { fields } else { nil }
        }
        #expect(bodies.count == 1, "the two logins already have agents")
        #expect(bodies.first?["name"] == .string("\(ProviderNames.name(.openrouter)), Spare"))
        #expect(bodies.first?["role"] == .string("general"))
        #expect(bodies.first?["provider"] == .string("openrouter"))
        #expect(!catalogModel.isEmpty)
        #expect(bodies.first?["model"] == .string(catalogModel))
        #expect(bodies.first?["credential_id"] == .string(tokenID.contractString))
        // Connecting an agent the app runs starts it on the server (credential_id is
        // what asks for that), so the app sends no separate start.
        #expect(Fixtures.calls(rig.owner, .startSeat).isEmpty)
        #expect(rig.model.agentRows.map(\.isConnected) == [true, true, true])
    }

    @Test("OB-15 a login with no agent is connected by the same request: the app runs it, which is what starts it")
    func loginConnectionAsksTheServerToStartIt() async {
        // The fake judges the request against the same credentials the workspace serves.
        let logins = Self.verifiedLogins
        let rig = await AssistantRig.make(credentials: logins, choice: .started)
        strictConnect(rig.owner, credentials: logins.credentials)
        await rig.model.startAgents()
        #expect(rig.model.agentFailure == nil, "the server's checks pass: verified logins, each with its own provider")
        let ids = Fixtures.calls(rig.owner, .connectSeat).compactMap { $0.body?["credential_id"]?.stringValue }
        #expect(ids == [Fixtures.loginID.contractString, Fixtures.secondLoginID.contractString])
        let providers = Fixtures.calls(rig.owner, .connectSeat).compactMap { $0.body?["provider"]?.stringValue }
        #expect(providers == ["claude", "codex"])
        #expect(rig.model.agentRows.map(\.isConnected) == [true, true])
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

    // MARK: the rendered second-login screen of OB-13 and OB-14

    /// Lets the hosted view settle, then runs `check` until it holds or time is up.
    private func settle(_ host: NSView, _ check: @MainActor () -> Bool) async -> Bool {
        await ShellFixtures.eventually(timeout: .seconds(3)) {
            host.layoutSubtreeIfNeeded()
            return check()
        }
    }

    @Test("OB-13 the rendered second-login screen asks for a different provider, says why, and marks the added provider")
    func secondLoginScreen() async throws {
        let rig = await AssistantRig.make(credentials: SetupFixtures.oneLogin, choice: .started)
        #expect(rig.model.screen == .secondLogin)
        let (window, host) = ProbeWindow.host(SetupAssistantScenes.view(rig.model, dark: false))
        defer { window.close() }
        #expect(await settle(host) { AXProbe.contains(SetupAssistantCopy.secondLoginTitle.text, in: host) })
        #expect(AXProbe.contains(SetupAssistantCopy.secondLoginBody.text, in: host))
        #expect(AXProbe.contains(SetupAssistantCopy.alreadyAdded.text, in: host), "the Claude tile is marked")
        let claude = try #require(AXProbe.all(in: host).first {
            AXProbe.text(of: $0).contains(SetupAssistantCopy.alreadyAdded.text) && AXProbe.role($0) == NSAccessibility.Role.button.rawValue
        })
        #expect(!AXProbe.isEnabled(claude), "a provider that already has a login cannot be picked")
        let continueButton = try #require(AXProbe.control(SetupAssistantCopy.continueButton.text, in: host))
        #expect(!AXProbe.isEnabled(continueButton), "Continue waits for a second provider")
        AXProbe.press(continueButton)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(rig.model.screen == .secondLogin, "pressing a disabled Continue goes nowhere")
    }

    @Test("OB-13 with a second provider added the rendered Continue is enabled and moves on to the agents")
    func secondLoginContinues() async throws {
        let rig = await AssistantRig.make(credentials: SetupFixtures.oneLogin, choice: .started)
        #expect(rig.model.screen == .secondLogin)
        rig.owner.script { $0.credentials = { SetupFixtures.twoLogins } }
        await rig.setup.load()
        let (window, host) = ProbeWindow.host(SetupAssistantScenes.view(rig.model, dark: false))
        defer { window.close() }
        #expect(await settle(host) { AXProbe.control(SetupAssistantCopy.continueButton.text, in: host) != nil })
        let continueButton = try #require(AXProbe.control(SetupAssistantCopy.continueButton.text, in: host))
        #expect(AXProbe.isEnabled(continueButton))
        #expect(AXProbe.press(continueButton))
        #expect(await settle(host) { rig.model.screen == .agents })
    }

    @Test("OB-14 'I only have one subscription' shows the explanation and a Continue with one button that works")
    func oneSubscriptionScreen() async throws {
        let rig = await AssistantRig.make(credentials: SetupFixtures.oneLogin, choice: .started)
        let (window, host) = ProbeWindow.host(SetupAssistantScenes.view(rig.model, dark: false))
        defer { window.close() }
        #expect(await settle(host) { AXProbe.control(SetupAssistantCopy.oneSubscription.text, in: host) != nil })
        #expect(!AXProbe.contains(SetupAssistantCopy.oneSubscriptionNote.text, in: host))
        #expect(AXProbe.control(SetupAssistantCopy.continueWithOne.text, in: host) == nil)

        let reveal = try #require(AXProbe.control(SetupAssistantCopy.oneSubscription.text, in: host))
        #expect(AXProbe.press(reveal))
        #expect(await settle(host) { AXProbe.control(SetupAssistantCopy.continueWithOne.text, in: host) != nil })
        #expect(AXProbe.contains(SetupAssistantCopy.oneSubscriptionNote.text, in: host))
        #expect(SetupAssistantCopy.oneSubscriptionNote.text.contains("wait in Needs you until a second provider is added"))
        #expect(SetupAssistantCopy.oneSubscriptionNote.text.contains("review rule off in Rules"))

        let proceed = try #require(AXProbe.control(SetupAssistantCopy.continueWithOne.text, in: host))
        #expect(AXProbe.press(proceed))
        #expect(await settle(host) { rig.model.screen == .agents })
    }
}
