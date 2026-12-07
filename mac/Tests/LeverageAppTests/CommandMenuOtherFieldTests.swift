import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

/// "Typing a digit in Other never picks a solution" (Directing, Command
/// menu), with the real Other field of a Needs you card holding the focus.
@MainActor
@Suite("Command menu Other field")
struct CommandMenuOtherFieldTests {
    @Test("a digit typed while the real Other field has focus picks nothing, and picks once nothing is editing")
    func digitInOtherNeverPicks() async throws {
        // The facts needs_you.json requires of an access request, so that a stray submission of Other
        // would build its command and be sent, not stopped as stale before any write.
        let requestID = UUID(uuidString: "88888888-8888-4888-8888-88888888aaaa")!
        var shown = NeedsYouFixtures.item(.accessRequest, seq: 1, id: UUID(), choices: [.cancel, .other], facts: [
            "access_request_id": .string(requestID.contractString),
            "asking_seat_id": .string(UUID(uuidString: "99999999-8888-4888-8888-88888888aaaa")!.contractString),
        ])
        shown.solutions = [InboxSolution(choice: .cancel, text: "Cancel the task."),
                          InboxSolution(choice: .other, text: "Other")]
        shown.revision = 4
        let item = shown
        let rig = ShellRig()
        rig.owner.script {
            $0.board = { NeedsYouFixtures.board() }
            $0.credentials = { NeedsYouFixtures.credentials() }
            $0.listInbox = { _, _ in NeedsYouFixtures.page([item]) }
            $0.submitSolution = { command, key in .completed(nil, key: key.value, command: .saveAccessResponse) }
        }
        let context = ScreenContext(owner: rig.owner, feed: EventFeed(owner: rig.owner),
                                    health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        context.navigator.open(inboxItem: item.id)
        await context.needsYou.load()
        let row = context.needsYou.row(for: item)
        let host = NSHostingView(rootView: CommandMenuHost(context: context) {
            NeedsYouRowView(row: row, model: context.needsYou, isSelected: true).environment(context)
        })
        let window = KeyTestWindow(contentRect: NSRect(x: -9000, y: -9000, width: 520, height: 360),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderInWithoutAnimation()
        defer {
            window.contentView = nil
            window.close()
            context.feed.stop()
        }
        host.layoutSubtreeIfNeeded()
        let monitor = try #require(Self.monitor(in: host))
        let digit = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18))

        // Control: with nothing editing, the digit is the shortcut for solution 1.
        window.makeFirstResponder(nil)
        #expect(monitor.route(digit))
        #expect(await ShellFixtures.eventually(timeout: .seconds(2)) { context.needsYou.solutionEditor != nil })
        context.needsYou.dismissSolution()

        // The card focuses Other the way a click on it, or pick number 2, does.
        context.needsYou.focusOther(on: row, sourceID: nil)
        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) {
            host.layoutSubtreeIfNeeded()
            return window.firstResponder is NSText
        }, "the real Other field takes the focus")
        // The window's key monitor sees the key first; when it lets it go, AppKit delivers it to the field.
        let typed = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18))
        if !monitor.route(typed) { window.sendEvent(typed) }
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) {
            context.needsYou.otherDrafts[item.id]?.text == "1"
        }, "the digit lands in the Other draft")
        // Work the keystroke started runs on the main actor after it; give it the time a write would take.
        let posted = await ShellFixtures.eventually(timeout: .milliseconds(500)) {
            rig.owner.calls.contains { $0.operation.method == .post }
        }
        #expect(!posted, "the keystroke submitted nothing")
        #expect(context.needsYou.solutionEditor == nil, "no solution was opened")
        #expect(context.needsYou.otherDrafts[item.id]?.text == "1")
        #expect(rig.owner.calls.filter { $0.operation.method == .post }.isEmpty, "nothing was submitted")
        #expect(context.needsYou.unavailableSolution == nil && context.needsYou.failures.isEmpty,
                "no submission was tried and stopped either")

        // Control: submitting the draft on purpose sends the one write a stray submission would have sent.
        await context.needsYou.submitOther(on: item.id)
        let writes = rig.owner.calls.filter { $0.operation.method == .post }
        #expect(writes.map(\.operation) == [.saveAccessResponse])
        #expect(writes.first?.path["rid"] == requestID.contractString)
    }

    private static func monitor(in view: NSView) -> MainWindowKeyMonitor? {
        (view as? MainWindowKeyMonitor) ?? view.subviews.lazy.compactMap { monitor(in: $0) }.first
    }
}

private final class KeyTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}
