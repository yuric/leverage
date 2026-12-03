import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

/// OB-7 and OB-8 of docs/onboarding/PRD.md through one mounted shell: the
/// window the owner sees, its own context and navigator, and the first read
/// its own `watchSetup` task makes.
@MainActor
@Suite("Setup opening")
struct SetupOpeningTests {
    /// A read the test holds back until it opens the gate.
    private actor Gate {
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiting.append($0) }
        }

        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    private struct Shell {
        let context: ScreenContext
        let window: NSWindow
        let host: NSView
        let rig: ShellRig
        let gate: Gate
    }

    private func mount(
        choice: SetupChoice, credentials: CredentialsList = CredentialsList(credentials: [], asOfSeq: 3),
        seats: SeatsList = SeatsList(seats: [], asOfSeq: 3), tasks: [BoardTask] = [], failing: Bool = false
    ) -> Shell {
        let rig = ShellRig()
        rig.runtime.fakeSetupProgress.stored.value = choice
        let gate = Gate()
        rig.owner.script {
            $0.credentials = {
                await gate.wait()
                if failing { throw URLError(.cannotConnectToHost) }
                return credentials
            }
            $0.seats = { seats }
            $0.board = { SetupFixtures.board(tasks, asOfSeq: 3) }
        }
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        let (window, host) = ProbeWindow.host(
            AppShell(context: context, settingsAreOpen: false, signOut: {}).frame(width: 1100, height: 760),
            width: 1100, height: 760)
        return Shell(context: context, window: window, host: host, rig: rig, gate: gate)
    }

    private func shows(_ text: String, in shell: Shell) -> Bool {
        shell.host.layoutSubtreeIfNeeded()
        return AXProbe.texts(in: shell.host).contains { $0.contains(text) }
    }

    private func settle(_ shell: Shell, _ condition: @MainActor () -> Bool) async -> Bool {
        await ShellFixtures.eventually(timeout: .seconds(5)) {
            shell.host.layoutSubtreeIfNeeded()
            return condition()
        }
    }

    // MARK: OB-8

    @Test("OB-8 a new installation's window shows neither the app nor the assistant until its first read answers, then the assistant")
    func nothingBeforeTheFirstRead() async {
        let shell = mount(choice: .notChosen)
        defer { shell.window.close() }
        try? await Task.sleep(for: .milliseconds(400))
        #expect(shell.context.setup.presentation == .undecided, "the read is held back")
        #expect(!shows(SetupAssistantCopy.setUpLater.text, in: shell), "no assistant yet")
        #expect(!shows(ShellCopy.tabBoard.text, in: shell), "no side pane or app yet")
        #expect(!shows(ShellCopy.addTask.text, in: shell))

        await shell.gate.open()
        #expect(await settle(shell) { shows(SetupAssistantCopy.setUpLater.text, in: shell) }, "the assistant opens")
        #expect(shell.context.setup.presentation == .assistant)
        #expect(!shows(ShellCopy.tabBoard.text, in: shell), "the assistant has no side pane")
    }

    @Test("OB-8 a workspace that already has setup shows the app with the checklist once the first read answers, never the assistant")
    func checklistAfterTheFirstRead() async {
        let shell = mount(choice: .skipped)
        defer { shell.window.close() }
        try? await Task.sleep(for: .milliseconds(400))
        #expect(!shows(ShellCopy.tabBoard.text, in: shell))
        #expect(!shows(SetupAssistantCopy.setUpLater.text, in: shell))

        await shell.gate.open()
        #expect(await settle(shell) { shows(ShellCopy.tabBoard.text, in: shell) }, "the app opens")
        #expect(shell.context.setup.presentation == .checklist)
        #expect(!shows(SetupAssistantCopy.setUpLater.text, in: shell))
    }

    @Test("OB-8 when the first read fails the same window shows the app as it is, and a later read brings the checklist, not the assistant")
    func failedFirstRead() async {
        let shell = mount(choice: .notChosen, failing: true)
        defer { shell.window.close() }
        try? await Task.sleep(for: .milliseconds(300))
        #expect(!shows(ShellCopy.tabBoard.text, in: shell))

        await shell.gate.open()
        #expect(await settle(shell) { shows(ShellCopy.tabBoard.text, in: shell) }, "the app shows as it is")
        #expect(shell.context.setup.presentation == .none)
        #expect(!shows(SetupAssistantCopy.setUpLater.text, in: shell))

        shell.rig.owner.script { $0.credentials = { CredentialsList(credentials: [], asOfSeq: 3) } }
        await shell.context.setup.load()
        #expect(shell.context.setup.presentation == .checklist)
        #expect(await settle(shell) { shows(ShellCopy.tabBoard.text, in: shell) })
        #expect(!shows(SetupAssistantCopy.setUpLater.text, in: shell), "never the assistant over the app")
    }

    // MARK: OB-7

    @Test("OB-7 on the checklist, steps turning true move the mounted shell's navigator nowhere and keep the checklist")
    func checklistStepsDoNotMoveTheOwner() async {
        let shell = mount(choice: .skipped)
        defer { shell.window.close() }
        await shell.gate.open()
        #expect(await settle(shell) { shell.context.setup.presentation == .checklist })
        shell.context.navigator.show(.credentials)
        let place = shell.context.navigator.place
        #expect(place == .credentials)

        shell.rig.owner.script {
            $0.credentials = { SetupFixtures.twoLogins }
            $0.seats = { SetupFixtures.twoAgents }
            $0.board = { SetupFixtures.board([SetupFixtures.task("Pocket to-do", .done)]) }
        }
        await shell.context.setup.load()
        #expect(shell.context.setup.facts.allDone)
        #expect(shell.context.setup.presentation == .checklist)
        try? await Task.sleep(for: .milliseconds(400))
        #expect(shell.context.navigator.place == .credentials, "the shell's own navigator did not move")
        #expect(shell.context.navigator.openTaskID == nil)
        #expect(!shell.context.navigator.isAddTaskPresented)
    }

    @Test("OB-7 in the assistant, steps turning true leave its screen and the shell's navigator where they were")
    func assistantStaysOnItsScreen() async {
        let rig = await AssistantRig.make()
        #expect(rig.model.screen == .welcome)
        rig.owner.script {
            $0.credentials = { SetupFixtures.twoLogins }
            $0.seats = { SetupFixtures.twoAgents }
        }
        await rig.setup.load()
        #expect(rig.setup.facts.isDone(.logins) && rig.setup.facts.isDone(.agents))
        #expect(rig.model.screen == .welcome)
        #expect(rig.navigator.place == .agents, "the navigator the assistant was given")
        #expect(rig.setup.presentation == .assistant)
    }
}
