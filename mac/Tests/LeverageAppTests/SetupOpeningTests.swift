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
        /// Whether a read has reached the gate.
        private(set) var entered = false

        func wait() async {
            entered = true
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
        /// The log the fake's events tail serves; a test appends to it to deliver an event.
        let events: Locked<[EventRecord]>

        /// Unmounts the shell, so its tasks end, and stops the event feed its reads started.
        @MainActor func close() {
            window.contentView = nil
            window.close()
            context.feed.stop()
        }
    }

    private func mount(
        choice: SetupChoice, credentials: CredentialsList = CredentialsList(credentials: [], asOfSeq: 3),
        seats: SeatsList = SeatsList(seats: [], asOfSeq: 3), tasks: [BoardTask] = [], failing: Bool = false
    ) -> Shell {
        let rig = ShellRig()
        rig.runtime.fakeSetupProgress.stored.value = choice
        let gate = Gate()
        let events = Locked<[EventRecord]>([])
        rig.owner.script {
            $0.credentials = {
                await gate.wait()
                if failing { throw URLError(.cannotConnectToHost) }
                return credentials
            }
            $0.seats = { seats }
            $0.board = { SetupFixtures.board(tasks, asOfSeq: 3) }
            // A long poll: what is past `after`, or, after a short wait, nothing new.
            $0.events = { after, limit, _ in
                let batch = Array(events.value.filter { $0.seq > after }.prefix(limit ?? 100))
                if batch.isEmpty {
                    try await Task.sleep(for: .milliseconds(50))
                    return EventsPage(events: [], nextAfterSeq: after)
                }
                return EventsPage(events: batch, nextAfterSeq: batch.last?.seq ?? after)
            }
        }
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        let (window, host) = ProbeWindow.host(
            AppShell(context: context, settingsAreOpen: false, signOut: {}).frame(width: 1100, height: 760),
            width: 1100, height: 760)
        return Shell(context: context, window: window, host: host, rig: rig, gate: gate, events: events)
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

    /// Waits until the shell's own first read has reached the gate and is held there.
    private func readIsHeld(_ shell: Shell) async -> Bool {
        let deadline = ContinuousClock.now + Patience.scaled(.seconds(5))
        while ContinuousClock.now < deadline {
            if await shell.gate.entered { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await shell.gate.entered
    }

    /// The hosted view drawn into a bitmap.
    private func pixels(_ view: NSView) -> Data? {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.bitmapData.map { Data(bytes: $0, count: rep.bytesPerPlane * max(rep.numberOfPlanes, 1)) }
    }

    /// What the window shows while setup has not decided: what an empty window of the same size
    /// shows. The reference is a plain AppKit view; nothing of the shell is mounted in it.
    private func expectEmptyWindow(_ shell: Shell, _ comment: Comment) {
        #expect(shell.context.setup.presentation == .undecided, comment)
        let blank = NSView(frame: NSRect(x: 0, y: 0, width: 1100, height: 760))
        let blankWindow = ProbeWindow(
            contentRect: NSRect(x: -9000, y: -9000, width: 1100, height: 760), styleMask: [.titled],
            backing: .buffered, defer: false)
        blankWindow.isReleasedWhenClosed = false
        blankWindow.contentView = blank
        defer { blankWindow.close() }
        let drawn = pixels(shell.host)
        #expect(drawn != nil && drawn == pixels(blank), "\(comment): the window is drawn empty")
        let elements = perceivable(in: shell.host)
        #expect(elements.isEmpty && perceivable(in: blank).isEmpty,
                "\(comment): nothing an assistive client can perceive: \(elements)")
    }

    /// What an assistive client can perceive: every reachable element that has a role of its own or
    /// says something. SwiftUI's unnamed structural node (AXUnknown, no text) carries nothing.
    private func perceivable(in root: NSView) -> [String] {
        root.layoutSubtreeIfNeeded()
        return accessible(in: root).compactMap { element in
            let role = AXProbe.role(element) ?? "", text = AXProbe.text(of: element)
            return role == "AXUnknown" && text.isEmpty ? nil : "\(role) \(text)"
        }
    }

    /// What an assistive client reaches: the accessibility children alone, without the views
    /// SwiftUI keeps hidden from it (the closed command menu's field).
    private func accessible(in root: NSObject, depth: Int = 0) -> [NSObject] {
        guard depth < 40 else { return [] }
        let children = (root.value(forKey: "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject }
        return children.flatMap { [$0] + accessible(in: $0, depth: depth + 1) }
    }

    // MARK: OB-8

    @Test("OB-8 a new installation's window shows neither the app nor the assistant until its first read answers, then the assistant")
    func nothingBeforeTheFirstRead() async {
        let shell = mount(choice: .notChosen)
        defer { shell.close() }
        #expect(await readIsHeld(shell), "the shell's own first read is out")
        expectEmptyWindow(shell, "a new installation")

        await shell.gate.open()
        #expect(await settle(shell) { shows(SetupAssistantCopy.setUpLater.text, in: shell) }, "the assistant opens")
        #expect(shell.context.setup.presentation == .assistant)
        #expect(!shows(ShellCopy.tabBoard.text, in: shell), "the assistant has no side pane")
    }

    @Test("OB-8 a workspace that already has setup shows the app with the checklist once the first read answers, never the assistant")
    func checklistAfterTheFirstRead() async {
        let shell = mount(choice: .skipped)
        defer { shell.close() }
        #expect(await readIsHeld(shell), "the shell's own first read is out")
        expectEmptyWindow(shell, "a workspace that already has setup")

        await shell.gate.open()
        #expect(await settle(shell) { shows(ShellCopy.tabBoard.text, in: shell) }, "the app opens")
        #expect(shell.context.setup.presentation == .checklist)
        #expect(!shows(SetupAssistantCopy.setUpLater.text, in: shell))
    }

    @Test("OB-8 when the first read fails the same window shows the app as it is, and a later read brings the checklist, not the assistant")
    func failedFirstRead() async {
        let shell = mount(choice: .notChosen, failing: true)
        defer { shell.close() }
        #expect(await readIsHeld(shell), "the shell's own first read is out")
        expectEmptyWindow(shell, "a first read that will fail")

        await shell.gate.open()
        #expect(await settle(shell) { shows(ShellCopy.tabBoard.text, in: shell) }, "the app shows as it is")
        #expect(shell.context.setup.presentation == .none)
        #expect(!shows(SetupAssistantCopy.setUpLater.text, in: shell))

        #expect(!shows(SetupChecklistCopy.title.text, in: shell), "no checklist while setup knows nothing")

        // The read can succeed now. An event arrives on the shell's own feed, and its setup reads again.
        shell.rig.owner.script { $0.credentials = { CredentialsList(credentials: [], asOfSeq: 3) } }
        shell.events.value = [ShellFixtures.event(seq: 20)]
        #expect(await settle(shell) { shows(SetupChecklistCopy.title.text, in: shell) },
                "the checklist appears in the same window")
        #expect(shell.context.setup.presentation == .checklist)
        #expect(!shows(SetupAssistantCopy.setUpLater.text, in: shell), "never the assistant over the app")
    }

    // MARK: OB-7

    @Test("OB-7 on the checklist, steps turning true move the mounted shell's navigator nowhere and keep the checklist")
    func checklistStepsDoNotMoveTheOwner() async {
        let shell = mount(choice: .skipped)
        defer { shell.close() }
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
