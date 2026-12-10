import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

@MainActor
@Suite("Option A Agents floor and 2-step Connect")
struct AgentsOptionATests {
    private func makeOwner(
        logins: [CredentialWithReading]? = nil,
        seats: SeatsList = Fixtures.seats()
    ) -> FakeOwnerAPI {
        let owner = Fixtures.owner(
            seats: seats,
            credentials: CredentialsList(credentials: logins ?? Fixtures.credentials().credentials, asOfSeq: 5))
        let newID = UUID()
        owner.script {
            $0.connectSeat = { _, key in
                .completed(SeatConnected(seatID: newID), key: key.value, command: .connectSeat)
            }
            $0.issueLandingPrompt = { seatID, connection, key in
                Fixtures.issuedPrompt(seatID, connection: connection, key: key)
            }
        }
        return owner
    }

    private func connectBody(_ owner: FakeOwnerAPI) -> [String: JSONValue] {
        guard case .object(let fields)? = Fixtures.calls(owner, .connectSeat).last?.body else { return [:] }
        return fields
    }

    // MARK: ProviderMarkView compact sizing & Option A copy

    @Test("ProviderMarkView compact variant renders every ProviderGroup in light and dark modes")
    func compactProviderMarkRenders() {
        for group in ProviderGroup.allCases {
            for scheme in [ColorScheme.light, .dark] {
                #expect(
                    Fixtures.draws(
                        ProviderMarkView(group: group, size: .compact).padding(4).environment(\.colorScheme, scheme),
                        width: 32, height: 32),
                    "\(group) \(scheme)")
            }
        }
    }

    @Test("Option A AgentsCopy cases contain no banned terms or email characters")
    func optionACopyClean() {
        let samples = [
            AgentsCopy.addAgent.text,
            AgentsCopy.summaryAgentCount(1),
            AgentsCopy.summaryAgentCount(3),
            AgentsCopy.summaryWorkingCount(2),
            AgentsCopy.summaryNeedsYouCount(1),
            AgentsCopy.floorNeedsYou.text,
            AgentsCopy.floorAccountWait.text,
            AgentsCopy.readyForNextTask.text,
            AgentsCopy.upNext("Ship invoice fixes"),
            AgentsCopy.pausedShort.text,
            AgentsCopy.waitingToJoin.text,
            AgentsCopy.detailsToggle.text,
            AgentsCopy.externalPromptTag.text,
            AgentsCopy.openItemShort.text,
            AgentsCopy.addAgentTitle.text,
            AgentsCopy.startsAutomatically.text,
            AgentsCopy.externalPromptSub.text,
            AgentsCopy.stepPickAccount.text,
            AgentsCopy.stepPickTool.text,
            AgentsCopy.stepPickRole.text,
            AgentsCopy.defaultModelShort.text,
            AgentsCopy.roleGeneralDesc.text,
            AgentsCopy.roleBuilderDesc.text,
            AgentsCopy.roleReviewerDesc.text,
            AgentsCopy.advancedTitle.text,
            AgentsCopy.advancedDefaultSummary.text,
            AgentsCopy.advancedCustomSummary.text,
            AgentsCopy.autoNameHint.text,
            AgentsCopy.agentNameLabel.text,
            AgentsCopy.customRoleNote(.planner),
            AgentsCopy.useExternalPrompt.text,
            AgentsCopy.useLoginInstead.text,
            AgentsCopy.addAgentButton.text,
        ]
        for line in samples {
            #expect(BannedTerms.found(in: line).isEmpty, "\(line)")
            #expect(!line.contains("@"), "\(line)")
        }
    }

    // MARK: AgentFloorModel & Presentation

    @Test("AgentFloorModel.teamSummary formats agent count, working count, and needs-you count cleanly")
    func teamSummaryFormatting() async throws {
        let owner = FakeOwnerAPI()
        let emptyFloor = try decodeFloor(cards: [])
        owner.script { $0.agentFloor = { _ in emptyFloor } }
        let model = AgentFloorModel(api: owner)
        #expect(model.teamSummary == nil)

        await model.load()
        #expect(model.teamSummary == "0 agents")

        let oneIdle = try decodeFloor(cards: [cardJSON(id: UUID(), name: "Gemini", state: "idle")])
        owner.script { $0.agentFloor = { _ in oneIdle } }
        await model.load()
        #expect(model.teamSummary == "1 agent")

        let threeMixed = try decodeFloor(cards: [
            cardJSON(id: UUID(), name: "Claude Main", state: "working"),
            cardJSON(id: UUID(), name: "Codex Reviewer", state: "reviewing"),
            cardJSON(id: UUID(), name: "Grok Wait", state: "waiting_on_you"),
            cardJSON(id: UUID(), name: "Gemini Idle", state: "idle"),
        ])
        owner.script { $0.agentFloor = { _ in threeMixed } }
        await model.load()
        #expect(model.teamSummary == "4 agents · 2 working · 1 needs you")
    }

    @Test("AgentFloorCardPresentation maps all states to concise labels, tones, calm idle, and external prompt flags")
    func cardPresentationStates() throws {
        let cases: [(FloorState, String, Tokens.Tone?, Bool)] = [
            (.working, "Working", .info, false),
            (.startingATask, "Starting a task", .info, false),
            (.reviewing, "Reviewing", .info, false),
            (.doingAJob, "Doing a job", .info, false),
            (.replyingInChat, "Replying in chat", .info, false),
            (.waitingOnYou, "Needs you", .wait, false),
            (.waitingForAnAccount, "Account wait", .wait, false),
            (.paused, "Paused", nil, true),
            (.stopped, "Stopped", .stop, false),
            (.notConnectedYet, "Not connected yet", nil, false),
            (.notConnected, "Not connected", .stop, false),
            (.idle, "Idle", nil, true),
        ]
        for (state, expectedLabel, expectedTone, expectedCalm) in cases {
            let floor = try decodeFloor(cards: [
                cardJSON(
                    id: UUID(), name: "Agent", provider: "codex", state: state.rawValue,
                    credentialID: state == .notConnectedYet ? nil : Fixtures.loginID),
            ])
            let card = try #require(floor.cards.first)
            let presentation = AgentFloorCardPresentation(card: card, asOf: floor.asOf)
            #expect(presentation.providerGroup == .openai)
            #expect(presentation.statusLabel == expectedLabel, "\(state)")
            #expect(presentation.statusTone == expectedTone, "\(state)")
            #expect(presentation.isCalmIdle == expectedCalm, "\(state)")
            #expect(presentation.isExternalPrompt == (state == .notConnectedYet), "\(state)")
            #expect(presentation.hasDetails)
        }
    }

    @Test("Option A AgentFloorContent hides technical details by default and reveals them when Details is clicked")
    func floorCardDetailsToggleAndEmptyState() async throws {
        let owner = FakeOwnerAPI()
        let empty = try decodeFloor(cards: [], disabled: [])
        owner.script { $0.agentFloor = { _ in empty } }
        let floor = AgentFloorModel(api: owner)
        let roster = RosterModel(api: owner, noteRead: { _ in })
        let needsYou = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in })
        await floor.load()

        let view = AgentFloorContent(
            floor: floor, roster: roster, needsYou: needsYou,
            connect: {}, openCredentials: {}, openTask: { _ in }, openItem: { _ in })

        let emptyProbe = HostedViewProbe(view, width: 700, height: 420)
        let emptyOCR = try emptyProbe.text()
        #expect(emptyOCR.contains("no agents yet"))
        #expect(emptyOCR.contains("add agent"))
        #expect(emptyOCR.contains("add a login"))

        let snapshot = try decodeFloor(cards: [
            cardJSON(
                id: Fixtures.builderID, name: "Claude Main", provider: "claude", role: "general",
                state: "working", credentialID: Fixtures.loginID,
                taskTitle: "Update pricing page toggle", passed: 2, total: 3),
            cardJSON(
                id: Fixtures.reviewerID, name: "Codex Reviewer", provider: "codex", role: "reviewer",
                state: "waiting_on_you", credentialID: Fixtures.secondLoginID,
                taskTitle: "Approve deploy to staging", oldestItem: true),
            cardJSON(
                id: Fixtures.ownID, name: "Gemini Builder", provider: "gemini", role: "builder",
                state: "idle", credentialID: nil, nextBuildTitle: "Tighten navbar spacing"),
        ])
        owner.script { $0.agentFloor = { _ in snapshot } }
        await floor.load()

        let probe = HostedViewProbe(view, width: 720, height: 640)
        let collapsedOCR = try probe.text()
        #expect(collapsedOCR.contains("3 agents"))
        #expect(collapsedOCR.contains("1 working"))
        #expect(collapsedOCR.contains("1 needs you"))
        #expect(collapsedOCR.contains("claude main"))
        #expect(collapsedOCR.contains("update pricing page toggle"))
        #expect(collapsedOCR.contains("codex reviewer"))
        #expect(collapsedOCR.contains("open item"))
        #expect(collapsedOCR.contains("gemini builder"))
        #expect(collapsedOCR.contains("up next: tighten navbar spacing"))
        #expect(!collapsedOCR.contains("may: work on tasks"))

        try probe.click(containing: "Details")
        let expandedOCR = try probe.text()
        #expect(expandedOCR.contains("may: work on tasks"))
    }

    // MARK: ConnectAgentModel Option A auto-naming, CredentialChoice & Advanced flags

    @Test("CredentialChoice enriches name, plan, providerGroup, and tileSubtitle without leaking email")
    func credentialChoiceEnrichment() {
        let login = CredentialWithReading(
            credential: Credential(
                id: UUID(), kind: .login, provider: .claude, name: "Claude Main",
                plan: "Max", accountEmail: "secret-email@example.invalid", state: .active, position: 1),
            reading: nil)
        let choice = ConnectAgentModel.CredentialChoice(login)
        #expect(choice.name == "Claude Main")
        #expect(choice.plan == "Max")
        #expect(choice.providerGroup == .anthropic)
        #expect(choice.label == "Claude, Claude Main")
        #expect(choice.tileSubtitle == "Claude · Max · Default model")
        #expect(!choice.tileSubtitle.contains("secret-email"))

        let token = Fixtures.token(UUID(), name: "Work", provider: .claudeApi, model: "claude-sonnet-5-5", position: 2)
        let tokenChoice = ConnectAgentModel.CredentialChoice(token)
        #expect(tokenChoice.name == "Work")
        #expect(tokenChoice.tokenModel == "claude-sonnet-5-5")
        #expect(tokenChoice.tileSubtitle == "Claude API · claude-sonnet-5-5")
    }

    @Test("ConnectAgentModel auto-names from provider and role, deduplicates case-insensitively, and allows immediate connect")
    func autoNamingAndImmediateConnect() async {
        let owner = makeOwner()
        let model = ConnectAgentModel(
            api: owner, copy: { _ in }, onConnected: {},
            existingAgentNames: ["claude general", "Claude General 2", "Codex Reviewer"])
        await model.load()

        #expect(model.customName.isEmpty)
        #expect(model.autoName == "Claude General 3")
        #expect(model.name == "Claude General 3")
        #expect(model.canConnect)
        #expect(!model.hasAdvancedCustomizations)

        model.role = .reviewer
        #expect(model.autoName == "Claude Reviewer")

        model.credentialID = Fixtures.secondLoginID
        #expect(model.autoName == "Codex Reviewer 2")

        model.customName = "Custom Agent"
        #expect(model.name == "Custom Agent")
        #expect(model.hasAdvancedCustomizations)

        model.customName = "   "
        #expect(model.name == "Codex Reviewer 2")
        #expect(!model.hasAdvancedCustomizations)

        await model.connect()
        #expect(connectBody(owner)["name"] == .string("Codex Reviewer 2"))
    }

    @Test("ConnectAgentModel preserves OB-41 preferredName without expanding Advanced and switches cleanly on another tile")
    func preferredNamePreservesOB41() async {
        let owner = makeOwner()
        let model = ConnectAgentModel(
            api: owner, copy: { _ in }, onConnected: {},
            preferredLoginID: Fixtures.secondLoginID, preferredName: "Codex, Team 2")
        await model.load()

        #expect(model.credentialID == Fixtures.secondLoginID)
        #expect(model.customName.isEmpty)
        #expect(model.autoName == "Codex, Team 2")
        #expect(model.name == "Codex, Team 2")
        #expect(!model.hasAdvancedCustomizations)

        model.credentialID = Fixtures.loginID
        #expect(model.autoName == "Claude General")
    }

    @Test("hasAdvancedCustomizations stays false for API token fixed model and flips true for non-default settings")
    func advancedCustomizationsAndSummary() async {
        let tables = ProviderTables.madeUp(tokensRunWork: [.claudeApi])
        let token = Fixtures.token(UUID(), name: "Work", provider: .claudeApi, model: "claude-sonnet-5-5", position: 2)
        let owner = makeOwner(logins: Fixtures.credentials().credentials + [token])
        let model = ConnectAgentModel(
            api: owner, copy: { _ in }, onConnected: {}, tables: tables,
            agentActionsEnabled: true, boardReadOffered: true, agentManagement: { true })
        await model.load()

        #expect(!model.hasAdvancedCustomizations)
        #expect(model.advancedSummary == AgentsCopy.advancedDefaultSummary.text)

        model.credentialID = token.credential.id
        #expect(!model.hasAdvancedCustomizations, "API token fixed model does not expand Advanced")

        model.credentialID = Fixtures.loginID
        model.role = .planner
        #expect(model.hasAdvancedCustomizations)
        #expect(model.advancedSummary != AgentsCopy.advancedDefaultSummary.text)
        model.role = .general

        model.strengthRank = AgentStrength.stronger.rawValue
        #expect(model.hasAdvancedCustomizations)
        model.strengthRank = AgentStrength.standard.rawValue

        model.permissions.create = false
        #expect(model.hasAdvancedCustomizations)
        model.permissions.create = true

        model.mayAddActions = true
        #expect(model.hasAdvancedCustomizations)
        model.mayAddActions = false

        model.boardRead.on = true
        #expect(model.hasAdvancedCustomizations)
        model.boardRead.on = false

        model.manage.isOn = false
        #expect(model.hasAdvancedCustomizations)
        model.manage.isOn = true
        #expect(!model.hasAdvancedCustomizations)
    }

    // MARK: ConnectAgentForm 2-step UI & HostedViewProbe

    @Test("Option A ConnectAgentForm shows 2 steps, keeps Advanced collapsed, expands on click, and toggles external mode")
    func connectSheetTwoStepAndDrawer() async throws {
        let owner = makeOwner()
        let model = ConnectAgentModel(api: owner, copy: { _ in }, onConnected: {})
        await model.load()

        let probe = HostedViewProbe(
            ConnectAgentForm(model: model, cancel: {}, addLogin: {}),
            width: 500, height: 680)
        let collapsed = try probe.text()
        #expect(collapsed.contains("add an agent"))
        #expect(collapsed.contains("1. which account should it run on?"))
        #expect(collapsed.contains("2. what should it do?"))
        #expect(collapsed.contains("general"))
        #expect(collapsed.contains("builder"))
        #expect(collapsed.contains("reviewer"))
        #expect(collapsed.contains("use an external prompt instead"))
        #expect(!collapsed.contains("how strong is its model"))
        #expect(!collapsed.contains("what this agent may do"))

        try probe.click(containing: "Advanced")
        let expanded = try probe.text()
        #expect(expanded.contains("agent name"))
        #expect(expanded.contains("what it does"))
        #expect(expanded.contains("how strong is its model"))
        #expect(expanded.contains("native: run on my login"))

        try probe.click(containing: "Use an external prompt instead")
        #expect(model.mode == .connectsOnItsOwn)
        let externalOCR = try probe.text()
        #expect(externalOCR.contains("1. which tool and connection?"))
        #expect(externalOCR.contains("run on a login instead"))

        let customized = ConnectAgentModel(api: owner, copy: { _ in }, onConnected: {})
        await customized.load()
        customized.role = .orchestrator
        let preExpanded = HostedViewProbe(
            ConnectAgentForm(model: customized, cancel: {}, addLogin: {}),
            width: 500, height: 680)
        let preExpandedOCR = try preExpanded.text()
        #expect(preExpandedOCR.contains("using orchestrator (in advanced)"))
        #expect(preExpandedOCR.contains("how strong is its model"))
    }

    @Test("Option A ConnectAgentForm auto-expands Advanced on server duplicate-name refusal")
    func duplicateNameAutoExpandsAdvanced() async throws {
        let owner = makeOwner()
        let refusal = Refusal(code: .duplicateName, ruleID: nil, reason: nil)
        owner.script {
            $0.connectSeat = { _, key in .refused(refusal, key: key.value, command: .connectSeat) }
        }
        let model = ConnectAgentModel(api: owner, copy: { _ in }, onConnected: {})
        await model.load()

        let (window, host) = ProbeWindow.host(
            ConnectAgentForm(model: model, cancel: {}, addLogin: {}), width: 500, height: 680)
        defer { window.close() }

        #expect(!AXProbe.contains(AgentsCopy.strengthLabel.text, in: host))
        await model.connect()
        #expect(model.nameLine == ShellCopy.refusalDuplicateName.text)
        let revealed = await ShellFixtures.eventually(timeout: .seconds(2)) {
            host.layoutSubtreeIfNeeded()
            return AXProbe.contains(ShellCopy.refusalDuplicateName.text, in: host)
        }
        #expect(revealed)

        model.mode = .connectsOnItsOwn
        model.provider = .grok
        #expect(model.nameLine == nil)
    }

    @Test("Option A ConnectAgentForm keeps Step 2 visible for Reviewer with only Gemini logins and renders ChangeAgentForm")
    func geminiOnlyReviewerAndChangeSheet() async throws {
        let gemini = Fixtures.credential(Fixtures.geminiLoginID, name: "Gemini", provider: .gemini)
        let owner = makeOwner(logins: [gemini])
        let model = ConnectAgentModel(api: owner, copy: { _ in }, onConnected: {})
        await model.load()
        model.role = .reviewer

        let probe = HostedViewProbe(
            ConnectAgentForm(model: model, cancel: {}, addLogin: {}),
            width: 500, height: 680)
        let ocr = try probe.text()
        #expect(ocr.contains("gemini logins can't review yet"))
        #expect(ocr.contains("2. what should it do?"))
        #expect(ocr.contains("general"))

        let change = ChangeAgentModel(
            api: owner, seat: Fixtures.seat(Fixtures.builderID, name: "Claude, Personal"),
            credentials: [], onChanged: {})
        #expect(Fixtures.draws(ChangeAgentForm(model: change, cancel: {}), width: 460, height: 560))
        #expect(Fixtures.draws(ChangeAgentForm(model: change, cancel: {}).environment(\.colorScheme, .dark), width: 460, height: 560))
    }

    // MARK: Helpers

    private func decodeFloor(cards: [String], disabled: [String] = []) throws -> AgentFloor {
        let json = """
        {
          "cards": [\(cards.joined(separator: ","))],
          "disabled_seats": [\(disabled.joined(separator: ","))],
          "counts": [],
          "reported_spend": 0,
          "done": 0,
          "as_of": "2026-12-01T08:15:00Z"
        }
        """
        return try LeverageJSON.decoder().decode(AgentFloor.self, from: Data(json.utf8))
    }

    private func cardJSON(
        id: UUID,
        name: String,
        provider: String = "claude",
        role: String = "general",
        state: String,
        credentialID: UUID? = Fixtures.loginID,
        taskTitle: String? = nil,
        passed: Int = 0,
        total: Int = 0,
        nextBuildTitle: String? = nil,
        oldestItem: Bool = false
    ) -> String {
        let cred = credentialID.map { "\"\($0.contractString)\"" } ?? "null"
        let workJSON: String
        if let taskTitle {
            workJSON = """
            {"kind":"task","task":{"id":"\(UUID().contractString)","title":"\(taskTitle)","project_id":null,"project_name":null},"started_at":"2026-12-01T08:00:00Z","criterion":"Checks pass","passed":\(passed),"total":\(total),"spent":0.5}
            """
        } else {
            workJSON = "null"
        }
        let nextJSON = nextBuildTitle.map {
            """
            {"id":"\(UUID().contractString)","title":"\($0)","project_id":null,"project_name":null}
            """
        } ?? "null"
        let itemJSON: String
        if oldestItem {
            let item = NeedsYouFixtures.item(.approval, seq: 4, id: UUID(), task: UUID())
            let data = (try? LeverageJSON.encoder().encode(item)) ?? Data("null".utf8)
            itemJSON = String(decoding: data, as: UTF8.self)
        } else {
            itemJSON = "null"
        }
        return """
        {
          "seat": {"id":"\(id.contractString)","name":"\(name)","provider":"\(provider)","role":"\(role)","enabled":true,"paused":\(state == "paused"),"wanted_running":true,"credential_id":\(cred),"permissions":{"work":true,"deliver":true,"create":true},"last_polled_at":"2026-12-01T08:14:00Z","present":true},
          "state":"\(state)",
          "since":"2026-12-01T08:10:00Z",
          "work":\(workJSON),
          "next_build_task":\(nextJSON),
          "open_mention_attempt_id":null,
          "reply_started_at":null,
          "waiting_for_credential_id":null,
          "credential_name":null,
          "reset_at":null,
          "wait_reason":null,
          "oldest_item":\(itemJSON),
          "more_items":0
        }
        """
    }
}
