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
/// first that the task is Done. Each order is driven through one mounted
/// shell, in Board and in List. At 780 points wide the lanes show 548
/// points: the Done lane starts out of view, centring the Working lane does
/// not bring it wholly in, and a list row is wider than what can be seen.
/// Nothing is lit while the board still shows the task unfinished, and once
/// the owner turns the spotlight off the board is not scrolled for it.
@MainActor
@Suite("Setup spotlight scroll")
struct SetupSpotlightScrollTests {
    enum Order: String, CaseIterable, Sendable {
        case setupFirst, boardFirst
    }

    @Test("OB-31 when the first task reaches Done it is scrolled wholly into the board and the spotlight lights it",
          arguments: ViewLayout.allCases, Order.allCases)
    func doneTaskIsScrolledIntoViewAndLit(layout: ViewLayout, order: Order) async throws {
        let shell = try await MountedShell(layout: layout)
        defer { shell.close() }

        // The task reaches Done, and the two reads learn it in the given order.
        shell.finishTask()
        switch order {
        case .setupFirst:
            await shell.context.setup.load()
            await shell.letTheShellRun()
            // The board still shows the task being built: nothing says it is done.
            #expect(shell.shown().map { !shell.showsDone($0.label) } == true, "\(layout): the board still shows it unfinished")
            #expect(shell.drawnNote() == nil, "\(layout): no note beside a task the board shows unfinished")
            await shell.context.board.load()
        case .boardFirst:
            await shell.context.board.load()
            await shell.letTheShellRun()
            await shell.context.setup.load()
        }
        let note = try #require(SetupGuide.visibleNote(shell.context.setup, navigator: shell.context.navigator))
        #expect(note.target == .doneTask)

        // What the owner sees: the task shown Done wholly inside the lanes, and
        // the spotlight's note drawn where it is placed for it.
        let lit = await shell.settle {
            guard let shown = shell.shown(), let drawn = shell.drawnNote() else { return false }
            return shell.showsDone(shown.label) && shell.isWhollyVisible(shown.frame) && shell.isPlaced(drawn, for: shown.frame)
        }
        let shown = try #require(shell.shown(), "the finished task is on the board")
        #expect(shell.showsDone(shown.label), "\(layout) \(order): it shows Done: \(shown.label)")
        let clip = shell.screenFrame(shell.lanes.contentView)
        #expect(lit, "\(layout) \(order): \(shown.frame) inside the lanes \(clip), note drawn: \(shell.drawnNote() != nil)")
        let drawn = try #require(shell.drawnNote(), "\(layout) \(order): the spotlight's note is drawn")
        #expect(shell.isPlaced(drawn, for: shown.frame),
                "note at \(shell.local(drawn).origin), placed for the task at \(shell.placed(for: shown.frame, size: drawn.size))")
    }

    /// Wide enough that the Working lane is in view without a scroll, so only
    /// what the card shows keeps it unlit.
    @Test("OB-31 a board refresh that fails leaves the task unlit while the board shows it unfinished",
          arguments: ViewLayout.allCases)
    func aFailedBoardRefreshLightsNothing(layout: ViewLayout) async throws {
        let shell = try await MountedShell(layout: layout, width: 1340)
        defer { shell.close() }

        shell.finishTask()
        await shell.context.setup.load()
        shell.boardFails.value = true
        await shell.context.board.load()
        #expect(SetupGuide.visibleNote(shell.context.setup, navigator: shell.context.navigator)?.target == .doneTask)

        let drawn = await shell.settle(timeout: .seconds(1)) { shell.drawnNote() != nil }
        #expect(!drawn, "\(layout): no note beside a task the board shows unfinished")
        let shown = try #require(shell.shown())
        #expect(shell.isWhollyVisible(shown.frame), "\(layout): the unfinished task is in view: \(shown.frame)")
        #expect(!shell.showsDone(shown.label), "\(layout): the board still shows the task unfinished: \(shown.label)")
    }

    @Test("OB-31 once the owner turns the spotlight off, a change to the board does not scroll it",
          arguments: ViewLayout.allCases)
    func aDismissedSpotlightLeavesTheScrollAlone(layout: ViewLayout) async throws {
        let shell = try await MountedShell(layout: layout, others: 12)
        defer { shell.close() }

        shell.finishTask()
        await shell.context.board.load()
        await shell.context.setup.load()
        #expect(await shell.settle { shell.drawnNote() != nil }, "\(layout): the finished task is lit")

        // Escape: the spotlight is off, and the owner picks another task, which brings it into view.
        shell.context.setup.notNow()
        #expect(await shell.settle { shell.drawnNote() == nil })
        let origin = shell.lanes.contentView.bounds.origin
        shell.selectOther()
        #expect(await shell.settle { shell.lanes.contentView.bounds.origin != origin }, "\(layout): the board scrolled to it")
        await shell.letTheShellRun()
        let before = shell.lanes.contentView.bounds.origin

        // Another finished task appears ahead of it, so the finished task moves.
        let place = shell.place()
        shell.board.update { $0.insert(MountedShell.summary("Another finished task", .done, priority: .high), at: 0) }
        await shell.context.board.load()
        await shell.letTheShellRun()
        #expect(shell.place() != place, "\(layout): the finished task moved, from \(String(describing: place))")
        #expect(shell.lanes.contentView.bounds.origin == before,
                "\(layout): the board stayed where the owner left it, \(before) then \(shell.lanes.contentView.bounds.origin)")
    }
}

/// One shell, mounted in a narrow window, with the setup checklist at its last
/// step: two providers, their agents, and a task still running.
@MainActor
private final class MountedShell {
    /// Narrow: the lanes show 548 points, and the Done lane starts out of view.
    static let narrow: CGFloat = 780
    let size: CGSize
    static let title = "Pocket to-do"
    let taskID: UUID
    let layout: ViewLayout
    let context: ScreenContext
    let board: Locked<[BoardTask]>
    /// While true, the board's read fails.
    let boardFails: Locked<Bool>
    let lanes: NSScrollView
    private let window: NSWindow
    private let host: NSView

    static func summary(_ title: String, _ state: TaskState, id: UUID = UUID(), priority: Priority = .normal) -> BoardTask {
        BoardTask(task: TaskSummary(
            id: id, title: title, details: nil, state: state, round: 0, workReference: nil, priority: priority))
    }

    init(layout: ViewLayout, others count: Int = 4, width: CGFloat = narrow) async throws {
        let size = CGSize(width: width, height: width == Self.narrow ? 560 : 800)
        self.size = size
        let taskID = SetupPoints.taskID
        let fails = Locked(false)
        self.taskID = taskID
        self.layout = layout
        boardFails = fails
        let rig = ShellRig()
        rig.runtime.fakeSetupProgress.stored.value = .skipped
        let others = (0..<count).map { Self.summary("Other task \($0)", .ready) }
        let board = Locked([Self.summary(Self.title, .working, id: taskID)] + others)
        rig.owner.script {
            $0.credentials = { SetupFixtures.twoLogins }
            $0.seats = { SetupFixtures.twoAgents }
            $0.board = {
                if fails.value { throw URLError(.cannotConnectToHost) }
                return SetupFixtures.board(board.value, asOfSeq: 5)
            }
        }
        self.board = board
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        context.navigator.boardLayout = layout
        let (window, host) = ScrollProbe.host(
            AppShell(context: context, settingsAreOpen: false, signOut: {})
                .frame(width: size.width, height: size.height),
            width: size.width, height: size.height)
        self.context = context
        self.window = window
        self.host = host

        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) {
            host.layoutSubtreeIfNeeded()
            return context.setup.presentation == .checklist && context.board.cards.contains { $0.id == taskID }
        })
        #expect(context.setup.facts.current == .done)
        #expect(SetupGuide.visibleNote(context.setup, navigator: context.navigator) == nil, "while the task runs nothing is lit")
        let lanes = try #require(Self.scrollViews(in: host).max {
            $0.documentView?.frame.width ?? 0 < $1.documentView?.frame.width ?? 0
        })
        if width == Self.narrow {
            let document = try #require(lanes.documentView)
            #expect(lanes.contentView.bounds.maxX < document.frame.width - 208, "the lanes are wider than can be seen")
        }
        self.lanes = lanes
    }

    /// Selects the first of the other tasks, as the owner clicking it would.
    func selectOther() {
        if layout == .list {
            context.navigator.selectListRow(context.boardListGroups.flatMap(\.rows).first { $0.card.title == "Other task 0" }?.id)
        } else {
            context.navigator.selectedBoardTaskID = context.board.cards.first { $0.title == "Other task 0" }?.id
        }
    }

    func close() {
        window.contentView = nil
        window.close()
        context.feed.stop()
    }

    func finishTask() {
        board.update { tasks in
            tasks = tasks.map { $0.task.id == taskID ? Self.summary(Self.title, .done, id: taskID) : $0 }
        }
    }

    /// Where the finished task is shown: its lane and place there, or its place in the list.
    func place() -> String {
        if layout == .list {
            return "row \(String(describing: context.boardListGroups.flatMap(\.rows).firstIndex { $0.id.task == taskID }))"
        }
        let lane = context.boardLanes.first { $0.cards.contains { $0.id == taskID } }
        return "\(String(describing: lane?.lane)) \(String(describing: lane?.cards.firstIndex { $0.id == taskID }))"
    }

    func settle(timeout: Duration = .seconds(5), _ condition: @MainActor () -> Bool) async -> Bool {
        let host = host
        return await ShellFixtures.eventually(timeout: timeout) { host.layoutSubtreeIfNeeded(); return condition() }
    }

    /// Lets the mounted shell act on what it learned (its scroll task) before the other read answers.
    func letTheShellRun() async {
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The finished task's card or list row as shown: its frame on screen and what it reads.
    func shown() -> (frame: CGRect, label: String)? {
        ScrollProbe.all(in: host).lazy.compactMap { element -> (CGRect, String)? in
            guard ScrollProbe.role(element) == NSAccessibility.Role.button.rawValue,
                  let label = ScrollProbe.label(element), label.contains(Self.title),
                  let frame = Self.frame(of: element), !frame.isEmpty else { return nil }
            return (frame, label)
        }.first
    }

    /// Whether the card or row reads as Done.
    func showsDone(_ label: String) -> Bool {
        label.contains(layout == .list ? AnalyticsCopy.state(.done).text : BoardCopy.lineFinished.text)
    }

    /// The part that is lit: the whole card, or a row's title cell, after its
    /// priority column (62 points), the row's padding and the gap (8 each).
    func litPart(of shown: CGRect) -> CGRect {
        guard layout == .list else { return shown }
        return CGRect(x: shown.minX + 78, y: shown.minY + 8, width: 230, height: shown.height - 16)
    }

    func isWhollyVisible(_ shown: CGRect) -> Bool {
        screenFrame(lanes.contentView).insetBy(dx: -1, dy: -1).contains(litPart(of: shown))
    }

    func drawnNote() -> CGRect? {
        guard let note = SetupGuide.visibleNote(context.setup, navigator: context.navigator) else { return nil }
        return ScrollProbe.all(in: host).lazy.filter { ScrollProbe.label($0) == note.accessibilityLabel }
            .compactMap(Self.frame(of:)).first
    }

    /// Where the spotlight places its note for a hole round what is lit.
    func placed(for shown: CGRect, size: CGSize) -> CGPoint {
        let side = SetupGuide.visibleNote(context.setup, navigator: context.navigator)?.side ?? .left
        let hole = SpotlightLayout.hole(around: local(litPart(of: shown)))
        return SpotlightLayout.place(hole: hole, side: side, note: size, in: self.size).note
    }

    func isPlaced(_ drawn: CGRect, for shown: CGRect) -> Bool {
        let expected = placed(for: shown, size: drawn.size)
        let origin = local(drawn).origin
        return abs(origin.x - expected.x) <= 1.5 && abs(origin.y - expected.y) <= 1.5
    }

    func screenFrame(_ view: NSView) -> CGRect {
        guard let window = view.window else { return .zero }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    /// A screen rectangle in the hosted view's own top-left coordinates, the
    /// coordinates the shell's spotlight layer draws in.
    func local(_ rect: CGRect) -> CGRect {
        let origin = screenFrame(host)
        return CGRect(x: rect.minX - origin.minX, y: origin.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func frame(of element: NSObject) -> CGRect? {
        (element.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let scroll = view as? NSScrollView { found.append(scroll) }
        for sub in view.subviews { found += scrollViews(in: sub) }
        return found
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
