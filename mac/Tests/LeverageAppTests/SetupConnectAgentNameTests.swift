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

    /// The Step 1 selected account tile, read from the tile button inside Step 1's account group.
    private func pickedLogin(in host: NSView) -> String? {
        let accountGroup = AXProbe.all(in: host).first {
            AXProbe.label($0) == AgentsCopy.stepPickAccount.text
        } ?? host
        return AXProbe.all(in: accountGroup).first { element in
            AXProbe.role(element) == NSAccessibility.Role.button.rawValue
                && element.responds(to: NSSelectorFromString("isAccessibilitySelected"))
                && (element.value(forKey: "isAccessibilitySelected") as? Bool) == true
        }.flatMap(AXProbe.label)
    }

    private func popUps(in host: NSView) -> [String] {
        AXProbe.all(in: host).filter { AXProbe.role($0) == NSAccessibility.Role.button.rawValue }.map(AXProbe.text(of:))
    }

    private func close(_ window: NSWindow, _ context: ScreenContext) {
        window.contentView = nil
        window.close()
        context.feed.stop()
    }

    private func nameField(in host: NSView) -> String? {
        guard let field = AXProbe.all(in: host).first(where: { AXProbe.role($0) == NSAccessibility.Role.textField.rawValue }) else {
            return nil
        }
        if let typed = AXProbe.stringValue(field), !typed.isEmpty { return typed }
        guard field.responds(to: NSSelectorFromString("accessibilityPlaceholderValue")) else { return nil }
        return field.value(forKey: "accessibilityPlaceholderValue") as? String
    }

    private func settled(_ host: NSView, _ wanted: String) async -> Bool {
        let loginReady = await ShellFixtures.eventually(timeout: .seconds(3)) {
            host.layoutSubtreeIfNeeded()
            return AXProbe.control(AgentsCopy.advancedTitle.text, in: host) != nil && pickedLogin(in: host) != nil
        }
        guard loginReady else { return false }
        if nameField(in: host) == nil, let advanced = AXProbe.control(AgentsCopy.advancedTitle.text, in: host) {
            AXProbe.press(advanced)
        }
        return await ShellFixtures.eventually(timeout: .seconds(3)) {
            host.layoutSubtreeIfNeeded()
            return nameField(in: host) == wanted
        }
    }

    @Test("OB-41 the Connect agent sheet opens on the next login with no agent, its name field filled with the login's name")
    func opensOnTheNextLogin() async {
        let (context, window, host) = await openSheet(seats: [SetupPoints.claudeAgent])
        defer { close(window, context) }
        #expect(context.setup.presentation == .checklist)
        #expect(await settled(host, "Codex, Team"), "name field: \(nameField(in: host) ?? "none")")
        #expect(pickedLogin(in: host) == "Codex, Team", "the login picker: \(popUps(in: host))")
    }

    @Test("OB-41 the sheet's name is numbered as in OB-15 when an agent already has it")
    func numberedWhenTaken() async {
        // An agent connected by prompt already holds the login's name.
        let namesake = Fixtures.seat(UUID(), name: "Codex, Team", role: .general, provider: .grok)
        let (context, window, host) = await openSheet(seats: [SetupPoints.claudeAgent, namesake])
        defer { close(window, context) }
        #expect(await settled(host, "Codex, Team 2"), "name field: \(nameField(in: host) ?? "none")")
        #expect(pickedLogin(in: host) == "Codex, Team", "the login picker: \(popUps(in: host))")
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
