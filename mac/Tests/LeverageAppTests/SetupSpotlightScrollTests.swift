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

    /// The board's layout and the window's width.
    enum Setting: String, CaseIterable, Sendable {
        case board, boardWithLegacyScrollers, list
        /// Wide enough that a note to the left of the row's title is pushed onto it.
        case listAt860

        var layout: ViewLayout {
            switch self {
            case .board, .boardWithLegacyScrollers: .board
            case .list, .listAt860: .list
            }
        }
        var width: CGFloat { self == .listAt860 ? 860 : MountedShell.narrow }
    }

    @Test("OB-31 when the first task reaches Done it is scrolled wholly into the board and the spotlight lights it",
          arguments: Setting.allCases, Order.allCases)
    func doneTaskIsScrolledIntoViewAndLit(setting: Setting, order: Order) async throws {
        let layout = setting.layout
        let shell = try await MountedShell(layout: layout, width: setting.width,
                                           legacyScrollers: setting == .boardWithLegacyScrollers)
        defer { shell.close() }

        // The task reaches Done, and the two reads learn it in the given order.
        switch order {
        case .setupFirst:
            shell.finishTaskForSetupOnly()
            await shell.loadSetup()
            await shell.letTheShellRun()
            // The board still shows the task being built: nothing says it is done.
            #expect(shell.shown().map { !shell.showsDone($0.label) } == true, "\(layout): the board still shows it unfinished")
            #expect(shell.drawnNote() == nil, "\(layout): no note beside a task the board shows unfinished")
            shell.finishTask()
            await shell.context.board.load()
        case .boardFirst:
            shell.finishTask()
            await shell.context.board.load()
            await shell.letTheShellRun()
            await shell.context.setup.load()
        }
        let note = try #require(SetupGuide.visibleNote(shell.context.setup, navigator: shell.context.navigator))
        #expect(note.target == .doneTask)

        try await shell.expectLit("\(setting) \(order)")
    }

    @Test("OB-31 a List row taller than the lanes is scrolled so its title is in view and lit")
    func aTallRowShowsItsTitle() async throws {
        let name = Array(repeating: "A project with a long name", count: 24).joined(separator: " ")
        let shell = try await MountedShell(layout: .list, projectName: name)
        defer { shell.close() }

        shell.finishTask()
        await shell.context.board.load()
        await shell.context.setup.load()
        #expect(await shell.settle { shell.shown() != nil })
        let shown = try #require(shell.shown())
        #expect(shown.frame.height > shell.screenFrame(shell.lanes.contentView).height,
                "the row is taller than the lanes: \(shown.frame)")
        try await shell.expectLit("tall row")
    }

    @Test("OB-34 while a board sheet is open the spotlight neither scrolls nor draws, and does once it closes",
          arguments: [false, true])
    func aBoardSheetHoldsTheSpotlight(legacyScrollers: Bool) async throws {
        let shell = try await MountedShell(layout: .board, legacyScrollers: legacyScrollers)
        defer { shell.close() }

        // Manage labels is open while the task finishes.
        shell.context.navigator.isManagingLabels = true
        #expect(await shell.settle { shell.context.setup.isSheetOpen }, "the open sheet is reported to setup")
        let origin = shell.lanes.contentView.bounds.origin
        shell.finishTask()
        await shell.context.board.load()
        await shell.context.setup.load()
        await shell.letTheShellRun()
        let drawn = await shell.settle(timeout: .seconds(1)) { shell.drawnNote() != nil }
        #expect(!drawn, "no note behind the open sheet")
        // The lanes' height can change as the card moves; across, the board stays put.
        #expect(shell.lanes.contentView.bounds.minX == origin.x,
                "the board did not scroll behind the sheet: \(origin) then \(shell.lanes.contentView.bounds.origin)")
        #expect(shell.shown().map { !shell.isWhollyVisible($0.frame) } == true, "the Done card is still out of view")

        // The sheet closes: the card is scrolled into view and lit.
        shell.context.navigator.isManagingLabels = false
        #expect(await shell.settle { !shell.context.setup.isSheetOpen })
        try await shell.expectLit("after the sheet")
    }

    @Test("OB-31 the last completed task clears the horizontal scroll bar", arguments: [ViewLayout.board, .list])
    func lastDoneCardClearsHorizontalScroller(layout: ViewLayout) async throws {
        let shell = try await MountedShell(layout: layout, legacyScrollers: true)
        defer { shell.close() }
        let earlier = (0..<12).map { MountedShell.summary("Earlier finished task \($0)", .done, priority: .high) }
        // Setup learns which task finished before the board reads the other Done tasks.
        shell.finishTask()
        await shell.context.setup.load()
        try #require(shell.context.setup.facts.doneTask?.id == shell.taskID)
        shell.board.update { tasks in tasks = earlier + tasks }
        await shell.context.board.load()
        await shell.letTheShellRun()
        if layout == .board {
            let lane = try #require(shell.context.boardLanes.first { $0.cards.contains { $0.id == shell.taskID } })
            try #require(lane.cards.count == 13 && lane.cards.last?.id == shell.taskID)
        } else {
            try #require(shell.context.boardListGroups.flatMap(\.rows).last?.id.task == shell.taskID)
        }
        let document = try #require(shell.lanes.documentView)
        #expect(document.bounds.height > shell.lanes.contentView.bounds.height)
        #expect(shell.lanes.bounds.height > shell.lanes.contentView.bounds.height)
        try await shell.expectLit("last finished task in \(layout)")
        guard layout == .board else { return }

        // Scrolling back by half a scrollbar covers only the bottom edge.
        let clip = shell.lanes.contentView
        let original = clip.bounds.origin
        let shown = try #require(shell.shown())
        let gutter = shell.lanes.bounds.height - clip.bounds.height
        let shift = shown.frame.minY - shell.screenFrame(clip).minY + gutter / 2
        clip.scroll(to: CGPoint(x: original.x, y: original.y - shift))
        shell.lanes.reflectScrolledClipView(clip)
        #expect(await shell.settle { shell.shown().map { !shell.isWhollyVisible($0.frame) } == true })
        #expect(await shell.settle { shell.drawnNote() == nil })
        clip.scroll(to: original)
        shell.lanes.reflectScrolledClipView(clip)
        try await shell.expectLit("after scrolling back above the horizontal scroller")
    }

    @Test("OB-31 a card partly behind a persistent scroll bar is not lit")
    func aPartlyClippedCardIsNotLit() async throws {
        let shell = try await MountedShell(layout: .board, legacyScrollers: true)
        defer { shell.close() }
        shell.finishTask()
        await shell.context.board.load()
        await shell.context.setup.load()
        try await shell.expectLit("before scrolling")
        let shown = try #require(shell.shown())
        let clip = shell.lanes.contentView
        let original = clip.bounds.origin
        let gutter = shell.lanes.bounds.width - clip.bounds.width
        let shift = shell.screenFrame(clip).maxX - shown.frame.maxX + gutter / 2
        clip.scroll(to: CGPoint(x: clip.bounds.minX - shift, y: clip.bounds.minY))
        shell.lanes.reflectScrolledClipView(clip)
        #expect(await shell.settle { shell.shown().map { !shell.isWhollyVisible($0.frame) } == true })
        #expect(await shell.settle { shell.drawnNote() == nil }, "no note while part of the card is under the scroller")
        clip.scroll(to: original)
        shell.lanes.reflectScrolledClipView(clip)
        try await shell.expectLit("after scrolling back")
    }

    @Test("a note above sits over the control, its right edge on the control's, the arrow between them")
    func placeAbove() {
        let hole = CGRect(x: 300, y: 400, width: 240, height: 50)
        let placed = SpotlightLayout.place(
            hole: hole, side: .above, note: CGSize(width: 292, height: 140), in: CGSize(width: 1000, height: 700))
        #expect(placed.arrow == CGPoint(x: 406, y: 364))
        #expect(placed.note == CGPoint(x: 248, y: 216))
    }

    @Test("a note goes on the side asked for when it fits there, or else on the first side with room")
    func noteSide() {
        let bounds = CGSize(width: 860, height: 560)
        let note = CGSize(width: 292, height: 150)
        let roomLeft = CGRect(x: 500, y: 100, width: 208, height: 87)
        #expect(SpotlightLayout.side(preferred: .left, hole: roomLeft, note: note, in: bounds) == .left)
        let title = CGRect(x: 288, y: 180, width: 242, height: 60)
        #expect(SpotlightLayout.side(preferred: .left, hole: title, note: note, in: bounds) == .below)
        let low = CGRect(x: 288, y: 460, width: 100, height: 60)
        #expect(SpotlightLayout.side(preferred: .left, hole: low, note: note, in: bounds) == .right)
        let lowTitle = CGRect(x: 288, y: 467, width: 242, height: 51)
        #expect(SpotlightLayout.side(preferred: .left, hole: lowTitle, note: note, in: bounds) == .above)
        let nowhere = CGRect(x: 200, y: 100, width: 460, height: 400)
        #expect(SpotlightLayout.side(preferred: .left, hole: nowhere, note: note, in: bounds) == .left)
    }

    /// Wide enough that the Working lane is in view without a scroll, so only
    /// what the card shows keeps it unlit.
    @Test("OB-31 a board refresh that fails leaves the task unlit while the board shows it unfinished",
          arguments: ViewLayout.allCases)
    func aFailedBoardRefreshLightsNothing(layout: ViewLayout) async throws {
        let shell = try await MountedShell(layout: layout, width: 1340)
        defer { shell.close() }

        // Only setup learns the task is done; the board's reads fail from
        // here on, its timed one included, while it still shows Working.
        shell.finishTaskForSetupOnly()
        await shell.loadSetup()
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
    nonisolated static let narrow: CGFloat = 780
    let size: CGSize
    static let title = "Pocket to-do"
    let taskID: UUID
    let layout: ViewLayout
    let context: ScreenContext
    let board: Locked<[BoardTask]>
    /// What every read but setup's own answers while it is set: the board
    /// before the task finished. See `finishTaskForSetupOnly`.
    private let boardBeforeSetupLearns: Locked<[BoardTask]?>
    /// While true, the board's read fails.
    let boardFails: Locked<Bool>
    let lanes: NSScrollView
    private let window: NSWindow
    private let host: NSView

    /// The finished task's project, when it has one.
    let projectID: UUID?
    /// The height of a list row's title cell, read from a row with a one-line title.
    private(set) var titleCellHeight: CGFloat = 0

    static func summary(
        _ title: String, _ state: TaskState, id: UUID = UUID(), projectID: UUID? = nil, priority: Priority = .normal
    ) -> BoardTask {
        BoardTask(task: TaskSummary(
            id: id, projectID: projectID, title: title, details: nil, state: state, round: 0, workReference: nil,
            priority: priority))
    }

    init(layout: ViewLayout, others count: Int = 4, width: CGFloat = narrow, projectName: String? = nil,
         legacyScrollers: Bool = false) async throws {
        let size = CGSize(width: width, height: width == Self.narrow ? 560 : 800)
        self.size = size
        let taskID = SetupPoints.taskID
        let fails = Locked(false)
        let beforeSetupLearns = Locked<[BoardTask]?>(nil)
        boardBeforeSetupLearns = beforeSetupLearns
        self.taskID = taskID
        self.layout = layout
        boardFails = fails
        let projectID = projectName.map { _ in UUID() }
        self.projectID = projectID
        let rig = ShellRig()
        rig.runtime.fakeSetupProgress.stored.value = .skipped
        let others = (0..<count).map { Self.summary("Other task \($0)", .ready) }
        let board = Locked([Self.summary(Self.title, .working, id: taskID, projectID: projectID)] + others)
        let projects = zip(projectID.map { [$0] } ?? [], projectName.map { [$0] } ?? []).map { id, name in
            Project(
                id: id, name: name, imaginarium: false, goal: "Collect examples", budget: nil, spent: 0, paused: false,
                briefVersion: 1, brief: [], pausedBy: nil, openTasks: 1, contentDeletedAt: nil)
        }
        rig.owner.script {
            $0.credentials = { SetupFixtures.twoLogins }
            $0.seats = { SetupFixtures.twoAgents }
            $0.board = {
                if fails.value { throw URLError(.cannotConnectToHost) }
                if !SetupRead.inProgress, let before = beforeSetupLearns.value {
                    return SetupFixtures.board(before, asOfSeq: 5)
                }
                return SetupFixtures.board(board.value, asOfSeq: 5)
            }
            $0.listProjects = { ProjectsList(projects: projects) }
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
                && context.paneProjects.count == projects.count
        })
        #expect(context.setup.facts.current == .done)
        #expect(SetupGuide.visibleNote(context.setup, navigator: context.navigator) == nil, "while the task runs nothing is lit")
        let lanes = try #require(Self.scrollViews(in: host).max {
            $0.documentView?.frame.width ?? 0 < $1.documentView?.frame.width ?? 0
        })
        if legacyScrollers {
            lanes.scrollerStyle = .legacy
            lanes.tile()
            host.layoutSubtreeIfNeeded()
            #expect(lanes.contentView.bounds.width < lanes.bounds.width, "the vertical scroller occupies part of the board")
        }
        if width == Self.narrow {
            let document = try #require(lanes.documentView)
            #expect(lanes.contentView.bounds.maxX < document.frame.width - 208, "the lanes are wider than can be seen")
        }
        self.lanes = lanes
        if layout == .list {
            let other = try #require(row(titled: "Other task 0"), "a row with a one-line title")
            titleCellHeight = other.frame.height - 16
        }
    }

    /// Requires the task shown Done, wholly inside the lanes, and the
    /// spotlight's note drawn beside what is lit, clear of it and of the arrow.
    func expectLit(_ name: String) async throws {
        let lit = await settle {
            guard let item = shown(), let drawn = drawnNote() else { return false }
            return showsDone(item.label) && isWhollyVisible(item.frame) && clears(drawn, of: item.frame)
        }
        let item = try #require(shown(), "\(name): the finished task is on the board")
        #expect(showsDone(item.label), "\(name): it shows Done: \(item.label)")
        let clip = screenFrame(lanes.contentView)
        #expect(isWhollyVisible(item.frame), "\(name): \(litPart(of: item.frame)) inside the lanes \(clip)")
        let drawn = try #require(drawnNote(), "\(name): the spotlight's note is drawn")
        #expect(lit && clears(drawn, of: item.frame),
                "\(name): note \(local(drawn)) beside \(local(litPart(of: item.frame))), in \(size)")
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

    /// The task reaches Done, but only setup's own read (`loadSetup`) learns
    /// it until `finishTask`. The mounted board reads by itself too, on its
    /// timer and on events; in a parallel run a case can outlast that timer,
    /// and a read of its own would show the task Done before the step that
    /// checks the board does not know it yet.
    func finishTaskForSetupOnly() {
        boardBeforeSetupLearns.value = board.value
        finishTasksOnBoard()
    }

    /// Setup reads where it stands, as its own read.
    func loadSetup() async {
        await SetupRead.$inProgress.withValue(true) { await context.setup.load() }
    }

    /// The task reaches Done, and every read learns it.
    func finishTask() {
        boardBeforeSetupLearns.value = nil
        finishTasksOnBoard()
    }

    private func finishTasksOnBoard() {
        board.update { tasks in
            tasks = tasks.map {
                $0.task.id == taskID ? Self.summary(Self.title, .done, id: taskID, projectID: projectID) : $0
            }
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
    func shown() -> (frame: CGRect, label: String)? { row(titled: Self.title) }

    private func row(titled title: String) -> (frame: CGRect, label: String)? {
        ScrollProbe.all(in: host).lazy.compactMap { element -> (CGRect, String)? in
            guard ScrollProbe.role(element) == NSAccessibility.Role.button.rawValue,
                  let label = ScrollProbe.label(element), label.contains(title),
                  let frame = Self.frame(of: element), !frame.isEmpty else { return nil }
            return (frame, label)
        }.first
    }

    /// Whether the card or row reads as Done.
    func showsDone(_ label: String) -> Bool {
        label.contains(layout == .list ? AnalyticsCopy.state(.done).text : BoardCopy.lineFinished.text)
    }

    /// The part that is lit, on screen: the whole card, or a row's title cell,
    /// at the row's top after its priority column (62 points), the row's
    /// padding and the gap (8 each). A row is one accessibility element, so
    /// the cell is found from the row.
    func litPart(of shown: CGRect) -> CGRect {
        guard layout == .list else { return shown }
        return CGRect(x: shown.minX + 78, y: shown.maxY - 8 - titleCellHeight, width: 230, height: titleCellHeight)
    }

    func isWhollyVisible(_ shown: CGRect) -> Bool {
        screenFrame(lanes.contentView).insetBy(dx: -1, dy: -1).contains(litPart(of: shown))
    }

    func drawnNote() -> CGRect? {
        guard let note = SetupGuide.visibleNote(context.setup, navigator: context.navigator) else { return nil }
        return ScrollProbe.all(in: host).lazy.filter { ScrollProbe.label($0) == note.accessibilityLabel }
            .compactMap(Self.frame(of:)).first
    }

    /// Whether the drawn note is inside the window, beside what is lit, and
    /// clear of it and of the arrow, which sits within 36 points of the lit
    /// part's hole (its 8-point gap and 28-point size).
    func clears(_ drawn: CGRect, of shown: CGRect) -> Bool {
        let note = local(drawn), lit = local(litPart(of: shown))
        let arrowRoom = lit.insetBy(dx: -SpotlightLayout.holePadding - 36, dy: -SpotlightLayout.holePadding - 36)
        let gap = [note.minX - lit.maxX, lit.minX - note.maxX, note.minY - lit.maxY, lit.minY - note.maxY].max() ?? 0
        return CGRect(origin: .zero, size: size).insetBy(dx: -1, dy: -1).contains(note)
            && !note.intersects(arrowRoom) && gap <= SpotlightLayout.holePadding + 45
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
        window.orderInWithoutAnimation()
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

/// Marks the reads setup makes from `MountedShell.loadSetup`.
private enum SetupRead {
    /// Whether the read in progress is setup's own.
    @TaskLocal static var inProgress = false
}
