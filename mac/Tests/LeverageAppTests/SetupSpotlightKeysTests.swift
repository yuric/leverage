import AppKit
import Carbon.HIToolbox
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// OB-33 of docs/onboarding/PRD.md: "Not now" and the Escape key turn the
/// spotlight off, "Show me" turns it on again, and it is on again at the next launch.
@MainActor
@Suite("Setup spotlight keys")
struct SetupSpotlightKeysTests {
    private final class Counter: @unchecked Sendable { var notNow = 0 }

    private func overlayWindow(
        note: SetupGuideNote, counter: Counter
    ) -> (NSWindow, NSHostingView<some View>) {
        let host = NSHostingView(rootView: SpotlightOverlay(
            note: note, target: CGRect(x: 300, y: 200, width: 120, height: 40), size: CGSize(width: 900, height: 600),
            notNow: { counter.notNow += 1 }, finish: {}))
        let window = EscapeTestWindow(
            contentRect: NSRect(x: -9000, y: -9000, width: 900, height: 600), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderInWithoutAnimation()
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func escape(in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: UInt16(kVK_Escape)))
    }

    @Test("OB-33 the Escape key presses the note's Not now, on every note the spotlight shows")
    func escapeIsNotNow() async throws {
        let setup = await SetupPoints.checklist([SetupPoints.claude])
        let note = try #require(SetupGuide.visibleNote(setup, navigator: Navigator()))
        let finishing = try #require(SetupGuide.note(for: SetupPoints.done, place: .board, taskPageOpen: false))
        #expect(finishing.offersFinish, "the last note's Finish setup is its main button; Escape is still Not now")
        for shown in [note, finishing] {
            let counter = Counter()
            let (window, _) = overlayWindow(note: shown, counter: counter)
            defer { window.close() }
            #expect(window.performKeyEquivalent(with: try escape(in: window)))
            #expect(counter.notNow == 1, "\(shown.title)")
        }
    }

    @Test("OB-33 Not now turns the spotlight off, Show me turns it on, and it is on again at the next launch")
    func relaunchTurnsItOn() async throws {
        let owner = SetupFixtures.emptyOwner()
        let store = FakeSetupProgressStore(stored: .skipped)
        let first = SetupModel(api: owner, store: store)
        await first.load()
        #expect(first.spotlightOn)
        first.notNow()
        #expect(!first.spotlightOn)
        #expect(SetupGuide.visibleNote(first, navigator: Navigator()) == nil)
        #expect(store.saves.value.isEmpty, "turning the spotlight off keeps nothing")

        // The next launch: a new model over what is kept.
        let relaunched = SetupModel(api: owner, store: store)
        await relaunched.load()
        #expect(relaunched.presentation == .checklist)
        #expect(relaunched.spotlightOn)
        #expect(SetupGuide.visibleNote(relaunched, navigator: Navigator()) != nil)

        first.showMe()
        #expect(first.spotlightOn)
    }
}

private final class EscapeTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}
