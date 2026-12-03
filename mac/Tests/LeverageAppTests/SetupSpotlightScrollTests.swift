import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

/// OB-31 of docs/onboarding/PRD.md: when the first task is Done, its card on
/// the task board is scrolled into view and lit.
///
/// Setup and the board read the workspace independently, so either can learn
/// first that the task is Done. Both orders are driven through one mounted
/// shell. At 780 points wide the lanes show 548 points: the Done lane starts
/// out of view, and centring the Working lane does not bring it wholly in.
@MainActor
@Suite("Setup spotlight scroll")
struct SetupSpotlightScrollTests {
    private let taskID = SetupPoints.taskID
    private static let size = CGSize(width: 780, height: 560)

    enum Order: String, CaseIterable, Sendable {
        case setupFirst, boardFirst
    }

    private func summary(_ title: String, _ state: TaskState, id: UUID = UUID()) -> BoardTask {
        BoardTask(task: TaskSummary(
            id: id, title: title, details: nil, state: state, round: 0, workReference: nil, priority: .normal))
    }

    private func screenFrame(_ view: NSView) -> CGRect {
        guard let window = view.window else { return .zero }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    private func frame(of element: NSObject) -> CGRect? {
        (element.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
    }

    /// A screen rectangle in the hosted view's own top-left coordinates, the
    /// coordinates the shell's spotlight layer draws in.
    private func local(_ rect: CGRect, in host: NSView) -> CGRect {
        let origin = screenFrame(host)
        return CGRect(x: rect.minX - origin.minX, y: origin.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let scroll = view as? NSScrollView { found.append(scroll) }
        for sub in view.subviews { found += scrollViews(in: sub) }
        return found
    }

    @Test("OB-31 when the first task reaches Done its card is scrolled wholly into the board and the spotlight lights it",
          arguments: Order.allCases)
    func doneCardIsScrolledIntoViewAndLit(order: Order) async throws {
        let rig = ShellRig()
        rig.runtime.fakeSetupProgress.stored.value = .skipped
        let others = (0..<4).map { summary("Other task \($0)", .ready) }
        let board = Locked([summary("Pocket to-do", .working, id: taskID)] + others)
        rig.owner.script {
            $0.credentials = { SetupFixtures.twoLogins }
            $0.seats = { SetupFixtures.twoAgents }
            $0.board = { SetupFixtures.board(board.value, asOfSeq: 5) }
        }
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        let (window, host) = ScrollProbe.host(
            AppShell(context: context, settingsAreOpen: false, signOut: {})
                .frame(width: Self.size.width, height: Self.size.height),
            width: Self.size.width, height: Self.size.height)
        defer {
            window.contentView = nil
            window.close()
            context.feed.stop()
        }
        func settle(_ condition: @MainActor () -> Bool) async -> Bool {
            await ShellFixtures.eventually(timeout: .seconds(5)) { host.layoutSubtreeIfNeeded(); return condition() }
        }
        /// Lets the mounted shell act on what it learned (its scroll task) before the other read answers.
        func letTheShellRun() async {
            for _ in 0..<20 {
                host.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        // The checklist is at its last step: two providers, their agents, a task still running.
        #expect(await settle { context.setup.presentation == .checklist && context.board.cards.contains { $0.id == taskID } })
        #expect(context.setup.facts.current == .done)
        #expect(SetupGuide.visibleNote(context.setup, navigator: context.navigator) == nil, "while the task runs nothing is lit")
        let lanes = try #require(scrollViews(in: host).max { $0.documentView?.frame.width ?? 0 < $1.documentView?.frame.width ?? 0 })
        let document = try #require(lanes.documentView)
        #expect(lanes.contentView.bounds.maxX < document.frame.width - 208, "the Done lane starts out of view")

        // The task reaches Done, and the two reads learn it in the given order.
        board.value = [summary("Pocket to-do", .done, id: taskID)] + others
        switch order {
        case .setupFirst:
            await context.setup.load()
            await letTheShellRun()
            await context.board.load()
        case .boardFirst:
            await context.board.load()
            await letTheShellRun()
            await context.setup.load()
        }
        let note = try #require(SetupGuide.visibleNote(context.setup, navigator: context.navigator))
        #expect(note.target == .doneTask)

        // What the owner sees: the Done card wholly inside the lanes, and the spotlight's note drawn beside it.
        func doneCard() -> CGRect? {
            ScrollProbe.all(in: host).lazy.filter {
                ScrollProbe.role($0) == NSAccessibility.Role.button.rawValue && ScrollProbe.label($0)?.contains("Pocket to-do") == true
            }.compactMap(frame(of:)).first { !$0.isEmpty }
        }
        func drawnNote() -> CGRect? {
            ScrollProbe.all(in: host).lazy.filter { ScrollProbe.label($0) == note.accessibilityLabel }.compactMap(frame(of:)).first
        }
        /// Where the spotlight places its note for a hole round `card`.
        func placed(for card: CGRect, size: CGSize) -> CGPoint {
            let hole = SpotlightLayout.hole(around: local(card, in: host))
            return SpotlightLayout.place(hole: hole, side: note.side, note: size, in: Self.size).note
        }
        func isPlaced(_ drawn: CGRect, for card: CGRect) -> Bool {
            let expected = placed(for: card, size: drawn.size)
            let origin = local(drawn, in: host).origin
            return abs(origin.x - expected.x) <= 1.5 && abs(origin.y - expected.y) <= 1.5
        }
        let shown = await settle {
            guard let card = doneCard(), let drawn = drawnNote() else { return false }
            return screenFrame(lanes.contentView).insetBy(dx: -1, dy: -1).contains(card) && isPlaced(drawn, for: card)
        }
        let card = try #require(doneCard(), "the Done card is on the board")
        #expect(shown, "\(order): card \(card) inside the lanes \(screenFrame(lanes.contentView)), note drawn: \(drawnNote() != nil)")
        let drawn = try #require(drawnNote(), "\(order): the spotlight's note is drawn")

        // The note sits where the spotlight places it for a hole round that card, so it lights that card.
        let noteFrame = local(drawn, in: host)
        let expected = placed(for: card, size: drawn.size)
        #expect(isPlaced(drawn, for: card),
                "note at \(noteFrame.origin), placed for the card at \(expected)")
    }
}

/// Reads the mounted shell through the accessibility tree, as an assistive
/// client would, in a window that is key for the test. SwiftUI's nodes are
/// plain `NSObject`s that answer the accessibility selectors, so they are
/// read through key-value coding.
@MainActor
private enum ScrollProbe {
    static func host<Content: View>(_ content: Content, width: CGFloat, height: CGFloat)
        -> (NSWindow, NSHostingView<Content>) {
        // SwiftUI builds its accessibility tree only for an assistive client.
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(
            true as NSNumber, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        NSApp.accessibilitySetValue(
            true as NSNumber, forAttribute: NSAccessibility.Attribute(rawValue: "AXManualAccessibility"))
        let host = NSHostingView(rootView: content)
        let window = ScrollProbeWindow(
            contentRect: NSRect(x: -9000, y: -9000, width: width, height: height), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private static func value(_ key: String, of object: NSObject) -> Any? {
        guard object.responds(to: Selector(key)) else { return nil }
        return object.value(forKey: key)
    }

    /// Every element under `root`, depth first.
    static func all(in root: NSObject, depth: Int = 0) -> [NSObject] {
        guard depth < 40 else { return [] }
        var children = (value("accessibilityChildren", of: root) as? [Any] ?? []).compactMap { $0 as? NSObject }
        if let view = root as? NSView {
            children += view.subviews.filter { sub in !children.contains { $0 === sub } }
        }
        return children.flatMap { [$0] + all(in: $0, depth: depth + 1) }
    }

    static func label(_ element: NSObject) -> String? { value("accessibilityLabel", of: element) as? String }
    static func role(_ element: NSObject) -> String? { value("accessibilityRole", of: element) as? String }
}

/// A window that is key for the test, so the shell lays out as it would in front.
private final class ScrollProbeWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}
