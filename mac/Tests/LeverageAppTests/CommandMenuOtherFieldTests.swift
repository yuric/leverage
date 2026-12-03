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
        var shown = NeedsYouFixtures.item(.accessRequest, seq: 1, id: UUID(), choices: [.cancel, .other])
        shown.solutions = [InboxSolution(choice: .cancel, text: "Cancel the task."),
                          InboxSolution(choice: .other, text: "Other")]
        shown.revision = 4
        let item = shown
        let rig = ShellRig()
        rig.owner.script {
            $0.board = { NeedsYouFixtures.board() }
            $0.credentials = { NeedsYouFixtures.credentials() }
            $0.listInbox = { _, _ in NeedsYouFixtures.page([item]) }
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
        window.orderBack(nil)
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
        #expect(context.needsYou.solutionEditor == nil, "no solution was opened")
        #expect(context.needsYou.otherDrafts[item.id]?.text == "1")
        #expect(rig.owner.calls.filter { $0.operation.method == .post }.isEmpty, "nothing was submitted")
    }

    private static func monitor(in view: NSView) -> MainWindowKeyMonitor? {
        (view as? MainWindowKeyMonitor) ?? view.subviews.lazy.compactMap { monitor(in: $0) }.first
    }
}

private final class KeyTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}
