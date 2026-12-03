import AppKit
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
    /// The production Connect agent sheet over a checklist workspace, hosted in a window.
    private func openSheet(seats: [Seat]) async -> (ScreenContext, NSWindow, NSView) {
        let rig = ShellRig()
        rig.runtime.fakeSetupProgress.stored.value = .skipped
        rig.owner.script {
            $0.credentials = { CredentialsList(credentials: [SetupPoints.claude, SetupPoints.codex], asOfSeq: 5) }
            $0.seats = { SeatsList(seats: seats, asOfSeq: 5) }
            $0.board = { SetupFixtures.board(asOfSeq: 5) }
        }
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        await context.setup.load()
        let (window, host) = ProbeWindow.host(
            ConnectAgentSheet(connected: {}, finish: {}, addLogin: {}).environment(context), width: 480, height: 640)
        return (context, window, host)
    }

    private func nameField(in host: NSView) -> String? {
        AXProbe.all(in: host).first { AXProbe.role($0) == NSAccessibility.Role.textField.rawValue }.flatMap(AXProbe.stringValue)
    }

    private func settled(_ host: NSView, _ wanted: String) async -> Bool {
        await ShellFixtures.eventually(timeout: .seconds(3)) {
            host.layoutSubtreeIfNeeded()
            return nameField(in: host) == wanted
        }
    }

    @Test("OB-41 the Connect agent sheet opens on the next login with no agent, its name field filled with the login's name")
    func opensOnTheNextLogin() async {
        let (context, window, host) = await openSheet(seats: [SetupPoints.claudeAgent])
        defer { window.close() }
        #expect(context.setup.presentation == .checklist)
        #expect(await settled(host, "Codex, Team"), "name field: \(nameField(in: host) ?? "none")")
        #expect(AXProbe.texts(in: host).contains { $0.contains("Codex, Team") && !$0.contains("Claude") },
                "the login picked is Codex, Team: \(AXProbe.texts(in: host))")
    }

    @Test("OB-41 the sheet's name is numbered as in OB-15 when an agent already has it")
    func numberedWhenTaken() async {
        // An agent connected by prompt already holds the login's name.
        let namesake = Fixtures.seat(UUID(), name: "Codex, Team", role: .general, provider: .grok)
        let (_, window, host) = await openSheet(seats: [SetupPoints.claudeAgent, namesake])
        defer { window.close() }
        #expect(await settled(host, "Codex, Team 2"), "name field: \(nameField(in: host) ?? "none")")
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
