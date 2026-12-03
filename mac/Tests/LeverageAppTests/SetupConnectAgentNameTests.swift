import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// OB-41 and OB-50 of docs/onboarding/PRD.md.
@MainActor
@Suite("Setup Connect agent and the Task board name")
struct SetupConnectAgentNameTests {
    private func ownerShowing() -> FakeOwnerAPI {
        let owner = FakeOwnerAPI()
        owner.script {
            $0.credentials = { CredentialsList(credentials: [SetupPoints.claude, SetupPoints.codex], asOfSeq: 5) }
        }
        return owner
    }

    /// What `ConnectAgentSheet` builds its model from, then the first read the sheet makes.
    private func sheetModel(over setup: SetupModel, owner: FakeOwnerAPI) async -> ConnectAgentModel {
        let model = ConnectAgentModel(
            api: owner, copy: { _ in }, onConnected: {},
            preferredLoginID: SetupChecklistHelp.preferredLoginID(setup),
            preferredName: SetupChecklistHelp.preferredAgentName(setup))
        await model.load()
        return model
    }

    @Test("OB-41 on the checklist Connect agent opens on the next login with no agent, named after it")
    func opensOnTheNextLogin() async {
        let setup = await SetupPoints.checklist([SetupPoints.claude, SetupPoints.codex], [SetupPoints.claudeAgent])
        let model = await sheetModel(over: setup, owner: ownerShowing())
        #expect(model.credentialID == Fixtures.secondLoginID)
        #expect(model.name == "Codex, Team")
    }

    @Test("OB-41 the name is numbered as in OB-15 when an agent already has it")
    func numberedWhenTaken() async {
        // An agent connected by prompt already holds the login's name.
        let namesake = Fixtures.seat(UUID(), name: "Codex, Team", role: .general, provider: .grok)
        let setup = await SetupPoints.checklist(
            [SetupPoints.claude, SetupPoints.codex], [SetupPoints.claudeAgent, namesake])
        let model = await sheetModel(over: setup, owner: ownerShowing())
        #expect(model.credentialID == Fixtures.secondLoginID)
        #expect(model.name == "Codex, Team 2")
    }

    @Test("OB-41 off the checklist Connect agent prefers no login and fills in no name")
    func notOffTheChecklist() async {
        let finished = await SetupPoints.checklist(
            [SetupPoints.claude, SetupPoints.codex], [SetupPoints.claudeAgent], choice: .finished)
        #expect(SetupChecklistHelp.preferredLoginID(finished) == nil)
        #expect(SetupChecklistHelp.preferredAgentName(finished) == nil)
    }

    @Test("OB-50 the first tab and the screen's title are Task board, and the setup sentences say task board")
    func taskBoardName() {
        #expect(SidePane.tabs.first?.place == .board)
        #expect(SidePane.tabs.first.map { $0.copy.text } == "Task board")
        #expect(ShellCopy.tabBoard.text == "Task board")
        for catalog in [SetupAssistantCopy.self, SetupChecklistCopy.self] as [any OwnerFacingCopy.Type] {
            for text in catalog.allTexts {
                #expect(text.range(of: #"\b[Bb]oard\b"#, options: .regularExpression) == nil || text.contains("task board"),
                        "\(text)")
            }
        }
    }
}
