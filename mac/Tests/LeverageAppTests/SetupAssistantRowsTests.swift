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

    /// What `connect_seat.rb` answers to a seat the app runs (one with a credential_id).
    enum ServerAnswer: Equatable, Sendable {
        case connected
        /// 422 invalid.
        case invalid
        /// 404 not found.
        case notFound
    }

    /// The checks of `ConnectSeat#load` and `#load_login`, in their order, with
    /// `ModelCatalog.problem(native: true)` for the model and effort.
    nonisolated static func serverAnswer(
        _ body: ConnectSeatRequest, credentials: [CredentialWithReading], tables: ProviderTables = .generated
    ) -> ServerAnswer {
        // load: a name, and a strength rank from 1 to 3 (1 when absent). The role is typed.
        guard !body.name.isEmpty, (1...3).contains(body.strengthRank ?? 1) else { return .invalid }
        guard let id = body.credentialID else { return .invalid }
        let found = credentials.first { $0.credential.id == id }?.credential
        // A credential that carries out work: its provider runs work, and a token has a model and a ceiling.
        if let found {
            let runnable = found.kind != .apiToken || (found.model?.isEmpty == false && found.runSpendCeiling != nil)
            guard tables.runsWork(found.provider), runnable else { return .invalid }
        }
        // Unknown or never verified: "No such login".
        guard let found, found.lastVerifiedAt != nil else { return .notFound }
        // A named provider must be the credential's; an absent one is taken from it.
        if let provider = body.provider, provider != found.provider { return .invalid }
        let model = body.model ?? "", effort = body.effort ?? ""
        let login = ModelCatalog.entry(for: found.provider)
        let token = ModelCatalog.tokenEntry(for: found.provider)
        if !model.isEmpty, login?.model(model) == nil, token?.model(model) == nil { return .invalid }
        if effort.isEmpty { return .connected }
        // An effort needs a model, a provider whose runner passes effort (a token provider has no
        // native_effort), and an effort that model lists.
        guard !model.isEmpty, login?.nativeEffort.value == true else { return .invalid }
        return login?.efforts(for: model).contains(effort) == true ? .connected : .invalid
    }

    /// The fake answers Connect as the server does, judging the credentials the workspace serves.
    private func strictConnect(_ owner: FakeOwnerAPI, credentials: [CredentialWithReading]) {
        owner.script {
            $0.connectSeat = { body, key in
                switch Self.serverAnswer(body, credentials: credentials) {
                case .connected: return .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat)
                case .invalid: throw TransportError(code: .invalid, message: "Invalid")
                case .notFound: throw TransportError(code: .notFound, message: "No such login")
                }
            }
        }
    }

    /// One case per check of `connect_seat.rb`, each against the verified Claude and Codex logins and
    /// an OpenRouter token with a model and a ceiling.
    @Test("the Connect fake answers as connect_seat.rb does", arguments: ConnectCase.all)
    func fakeMatchesTheServer(_ example: ConnectCase) {
        let unverified = Fixtures.credential(UUID(uuidString: "abababab-abab-4bab-8bab-abababababab")!,
                                             name: "Old", provider: .grok, position: 4)
        let noModel = CredentialWithReading(credential: Credential(
            id: ConnectCase.noModelTokenID, kind: .apiToken, provider: .openrouter, name: "Bare", position: 5,
            model: nil, lastVerifiedAt: Self.verifiedAt, runSpendCeiling: "2.00"))
        let noCeiling = CredentialWithReading(credential: Credential(
            id: ConnectCase.noCeilingTokenID, kind: .apiToken, provider: .openrouter, name: "Open", position: 6,
            model: ConnectCase.tokenModel, lastVerifiedAt: Self.verifiedAt, runSpendCeiling: nil))
        let served = Self.verifiedLogins.credentials + [token(model: ConnectCase.tokenModel), unverified, noModel, noCeiling]
        #expect(!ConnectCase.tokenModel.isEmpty && ConnectCase.claudeModel != nil && ConnectCase.codexModel != nil,
                "the catalog offers the models the cases name")
        #expect(Self.serverAnswer(example.body, credentials: served) == example.answer, "\(example.rule)")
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

    @Test("OB-12 an added provider's rendered tile still names its tool, and an added Gemini still says it does not review")
    func addedTileKeepsItsLines() async throws {
        let gemini = CredentialsList(
            credentials: [Fixtures.credential(Fixtures.loginID, name: "Personal", provider: .gemini, position: 1)], asOfSeq: 11)
        let rig = await AssistantRig.make(credentials: gemini, choice: .started)
        #expect(rig.model.screen == .secondLogin)
        let (window, host) = ProbeWindow.host(SetupAssistantScenes.view(rig.model, dark: false))
        defer { window.close() }
        #expect(await settle(host) { AXProbe.contains(SetupAssistantCopy.alreadyAdded.text, in: host) })
        let tile = try #require(AXProbe.all(in: host).first {
            AXProbe.text(of: $0).contains(SetupAssistantCopy.alreadyAdded.text) && AXProbe.role($0) == NSAccessibility.Role.button.rawValue
        })
        let text = AXProbe.text(of: tile)
        #expect(text.contains(SetupAssistantCopy.runsIn.filled(["tool": ProviderNames.tool(.gemini)])), "\(text)")
        #expect(text.contains(SetupAssistantCopy.geminiTileNote.text), "\(text)")
        #expect(!AXProbe.isEnabled(tile), "an added provider still cannot be picked")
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

/// A Connect request and what `connect_seat.rb` answers to it.
struct ConnectCase: Sendable, CustomTestStringConvertible {
    let rule: String
    let body: ConnectSeatRequest
    let answer: SetupAssistantRowsTests.ServerAnswer
    var testDescription: String { rule }

    static let tokenID = UUID(uuidString: "99999999-9999-4999-8999-999999999999")!
    static let noModelTokenID = UUID(uuidString: "cdcdcdcd-cdcd-4dcd-8dcd-cdcdcdcdcdcd")!
    static let noCeilingTokenID = UUID(uuidString: "efefefef-efef-4fef-8fef-efefefefefef")!
    static let tokenModel = ModelCatalog.tokenEntry(for: .openrouter)?.models.first?.id ?? ""
    /// A Claude model with efforts, and one of them (Claude's runner passes effort).
    static let claudeModel = ModelCatalog.entry(for: .claude)?.models.first { $0.efforts?.values.isEmpty == false }
    /// A Codex model: Codex's runner passes no effort, so any effort is refused.
    static let codexModel = ModelCatalog.entry(for: .codex)?.models.first

    private static func request(
        _ credential: UUID?, provider: Provider?, model: String? = nil, effort: String? = nil,
        name: String = "Agent", rank: Int? = nil
    ) -> ConnectSeatRequest {
        ConnectSeatRequest(name: name, role: .general, provider: provider, model: model, effort: effort,
                           strengthRank: rank, credentialID: credential)
    }

    static let all: [ConnectCase] = {
        let claude = AgentFixtures.loginID, codex = AgentFixtures.secondLoginID
        let claudeModel = Self.claudeModel?.id ?? "", claudeEffort = Self.claudeModel?.efforts?.values.first ?? ""
        let codexModel = Self.codexModel?.id ?? ""
        return [
            ConnectCase(rule: "a verified token with its catalog model connects",
                        body: request(tokenID, provider: .openrouter, model: tokenModel), answer: .connected),
            ConnectCase(rule: "a null provider is taken from the credential",
                        body: request(tokenID, provider: nil, model: tokenModel), answer: .connected),
            ConnectCase(rule: "a token with the tool's default model connects",
                        body: request(tokenID, provider: .openrouter), answer: .connected),
            ConnectCase(rule: "a token provider has no native effort: any effort is invalid",
                        body: request(tokenID, provider: .openrouter, model: tokenModel, effort: "high"), answer: .invalid),
            ConnectCase(rule: "a model the provider's catalog does not list is invalid",
                        body: request(tokenID, provider: .openrouter, model: "example/model"), answer: .invalid),
            ConnectCase(rule: "naming another provider than the credential's is invalid",
                        body: request(tokenID, provider: .claude, model: tokenModel), answer: .invalid),
            ConnectCase(rule: "a token with no model carries out no work: invalid",
                        body: request(noModelTokenID, provider: .openrouter), answer: .invalid),
            ConnectCase(rule: "a token with no per-run spend ceiling carries out no work: invalid",
                        body: request(noCeilingTokenID, provider: .openrouter, model: tokenModel), answer: .invalid),
            ConnectCase(rule: "an unknown credential is not found",
                        body: request(UUID(), provider: .claude), answer: .notFound),
            ConnectCase(rule: "an unverified login is not found",
                        body: request(UUID(uuidString: "abababab-abab-4bab-8bab-abababababab")!, provider: .grok),
                        answer: .notFound),
            ConnectCase(rule: "a login with its catalog model and one of its efforts connects",
                        body: request(claude, provider: .claude, model: claudeModel, effort: claudeEffort), answer: .connected),
            ConnectCase(rule: "an effort without a model is invalid",
                        body: request(claude, provider: .claude, effort: claudeEffort), answer: .invalid),
            ConnectCase(rule: "an effort the model does not list is invalid",
                        body: request(claude, provider: .claude, model: claudeModel, effort: "not-an-effort"), answer: .invalid),
            ConnectCase(rule: "a login whose runner passes no effort refuses one (Codex)",
                        body: request(codex, provider: .codex, model: codexModel, effort: "high"), answer: .invalid),
            ConnectCase(rule: "a seat needs a name", body: request(claude, provider: .claude, name: ""), answer: .invalid),
            ConnectCase(rule: "a strength rank outside 1 to 3 is invalid",
                        body: request(claude, provider: .claude, rank: 4), answer: .invalid),
        ]
    }()
}
