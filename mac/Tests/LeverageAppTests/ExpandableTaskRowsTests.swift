import AppKit
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

@MainActor
struct ExpandableTaskRowsTests {
    @Test func blockedTaskExpandsInJustItsChosenLabelAndKeepsItsPlaceOnReturn() async throws {
        let alpha = WorkspaceLabel(id: UUID(), name: "Alpha", colour: .teal)
        let beta = WorkspaceLabel(id: UUID(), name: "Beta", colour: .purple)
        let task = TaskScreenFixtures.summary(.working, details: "Inspect the invoice totals.", priority: .high)
        let blocked = BoardTask(task: task, blocked: true, holdReasons: [.ownerQuestion], labels: [alpha, beta])
        let owner = TaskScreenFixtures.owner(board: TaskScreenFixtures.board([blocked]))
        let criteria = [
            TaskScreenFixtures.criterion("Review totals", taskID: task.id, position: 2, kind: .review),
            TaskScreenFixtures.criterion("Match the lines", taskID: task.id, position: 1, state: .passed),
        ]
        owner.script { $0.task = { _ in TaskScreenFixtures.page(task, criteria: criteria) } }
        var reads = [Int]()
        let model = BoardModel(api: owner, noteRead: { reads.append($0) })
        let navigator = Navigator()
        navigator.boardLayout = .list
        navigator.boardGrouping = .label
        navigator.boardSorting = .spend
        let filter = navigator.boardFilter
        let card = BoardCard(task: blocked, seatNames: [:], reviewerSeatExists: true)
        let groups = BoardListGroup.make(cards: [card], grouping: navigator.boardGrouping,
                                         sorting: navigator.boardSorting, projects: [])
        #expect(card.lane == .blocked)
        #expect(groups.map(\.rows.count) == [1, 1])
        let first = groups[0].rows[0].id
        let second = groups[1].rows[0].id
        let expansion = model.rowExpansion
        #expect(expansion.preview(for: second) == nil)
        expansion.setExpanded(true, for: second)
        #expect(expansion.preview(for: first) == nil)
        let preview = try #require(expansion.preview(for: second))
        #expect(owner.calls.isEmpty)
        await preview.load()
        #expect(preview.details == task.details)
        #expect(preview.criteria.map(\.text) == ["Match the lines", "Review totals"])
        #expect(preview.criteria.map(\.isDone) == [true, false])
        #expect(reads == [20])

        navigator.selectListRow(second)
        navigator.open(task: second.task)
        #expect(navigator.openTaskID == task.id)
        navigator.closeTask()
        #expect(navigator.selectedListRowID == second)
        #expect(expansion.preview(for: second) === preview)
        expansion.setExpanded(false, for: second)
        #expect(expansion.preview(for: second) == nil)
        #expect(navigator.boardLayout == .list)
        #expect(navigator.boardGrouping == .label)
        #expect(navigator.boardSorting == .spend)
        #expect(navigator.boardFilter == filter)
        #expect(owner.calls.map(\.operation) == [.getTask])
    }

    @Test func tabThenReturnOpensTheFocusedTaskThroughTheWindowKeyboard() async throws {
        let rig = ShellRig()
        let context = rig.context(subscriptionAccount: nil)
        let first = TaskScreenFixtures.summary(title: "Draft the invoice")
        let second = TaskScreenFixtures.summary(title: "Review the invoice")
        rig.owner.script {
            $0.board = { TaskScreenFixtures.board([BoardTask(task: first), BoardTask(task: second)]) }
            $0.seats = { TaskScreenFixtures.seats() }
        }
        await context.board.load()
        context.navigator.boardLayout = .list
        let probe = HostedViewProbe(CommandMenuHost(context: context) {
            BoardContent(model: context.board, navigator: context.navigator, projects: [],
                         open: { context.navigator.open(task: $0) })
                .environment(context)
                .environment(\.themeLayout, ThemeLayout(expandableRows: true))
        }, width: 860, height: 560)
        let monitor = try #require(probe.views(ofType: MainWindowKeyMonitor.self).first)
        func key(_ character: String, code: UInt16) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: probe.window.windowNumber, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
        }
        #expect(monitor.route(try key("\u{F701}", code: 125)))
        probe.settle()
        #expect(context.navigator.selectedBoardTaskID == first.id)
        probe.window.sendEvent(try key("\t", code: 48))
        probe.settle()
        #expect(context.navigator.selectedBoardTaskID == second.id)
        #expect(monitor.route(try key("\r", code: 36)))
        #expect(context.navigator.openTaskID == second.id)
    }

    @Test func keyboardAndPointerRestoreTheSecondRowWhenReturningFromItsPage() async throws {
        let alpha = WorkspaceLabel(id: UUID(), name: "Alpha", colour: .teal)
        let beta = WorkspaceLabel(id: UUID(), name: "Beta", colour: .purple)
        let task = TaskScreenFixtures.summary(.working, title: "Inspect the invoice", details: "Check all totals")
        let blocked = BoardTask(task: task, blocked: true, holdReasons: [.ownerQuestion], labels: [alpha, beta])
        let owner = TaskScreenFixtures.owner(board: TaskScreenFixtures.board([blocked]))
        let criterion = TaskScreenFixtures.criterion("Count every line", taskID: task.id)
        owner.script { $0.task = { _ in TaskScreenFixtures.page(task, criteria: [criterion]) } }
        let model = BoardModel(api: owner, noteRead: { _ in })
        await model.load()
        let navigator = Navigator()
        navigator.boardLayout = .list
        navigator.boardGrouping = .label
        let first = BoardListGroup.Row.ID(group: .label(alpha.id), task: task.id)
        let second = BoardListGroup.Row.ID(group: .label(beta.id), task: task.id)
        let path = ReturnPath(model: model, navigator: navigator)
        let probe = HostedViewProbe(path, width: 860, height: 560)
        func press(_ character: String, code: UInt16) throws {
            let key = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: code == 49 ? [] : [.numericPad, .function],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: probe.window.windowNumber,
                context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false,
                keyCode: code))
            probe.window.sendEvent(key)
            probe.settle(0.1)
        }
        navigator.selectListRow(second)
        probe.settle()
        try press("\u{F703}", code: 124)
        #expect(model.rowExpansion.preview(for: first) == nil)
        let preview = try #require(model.rowExpansion.preview(for: second))
        #expect(await ShellFixtures.eventually { preview.state == .loaded })
        probe.settle()
        #expect(try probe.text().contains("count every line"))
        navigator.selectListRow(first)
        probe.settle()
        try probe.click(containing: "Open task")
        #expect(navigator.openTaskID == task.id)
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        owner.script {
            $0.task = { _ in
                for await _ in release.stream {}
                return TaskScreenFixtures.page(
                    TaskScreenFixtures.summary(.done, id: task.id),
                    events: [TaskScreenFixtures.event(.contentDeleted, seq: 21, taskID: task.id)], asOfSeq: 21)
            }
        }
        navigator.closeTask()
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) {
            owner.calls.filter { $0.operation == .getTask }.count == 2
        })
        probe.settle()
        let loading = try probe.text()
        #expect(!loading.contains("count every line"))
        #expect(!loading.contains("check all totals"))
        #expect(loading.contains("loading the task"))
        release.continuation.finish()
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { preview.isContentDeleted })
        probe.settle()
        #expect(try probe.text().contains("content was deleted"))
        #expect(navigator.selectedListRowID == second)
        try press(" ", code: 49)
        #expect(model.rowExpansion.preview(for: second) == nil)
        let titles = try probe.lines().filter { $0.text.lowercased().contains("inspect the invoice") }
        let target = try #require(titles.min { $0.center.y < $1.center.y })
        try probe.click(at: target.center)
        #expect(model.rowExpansion.preview(for: second) != nil)
        path.appearance.layout = ThemeLayout()
        probe.settle()
        #expect(model.rowExpansion.preview(for: second) == nil)
        #expect(navigator.selectedListRowID == second)
        #expect(navigator.boardLayout == .list)
        #expect(navigator.boardGrouping == .label)
        try probe.click(at: target.center)
        #expect(model.rowExpansion.preview(for: second) == nil)
        path.appearance.layout = ThemeLayout(expandableRows: true)
        probe.settle()
        try press(" ", code: 49)
        #expect(model.rowExpansion.preview(for: second) != nil)
        try press("\u{F702}", code: 123)
        #expect(model.rowExpansion.preview(for: second) == nil)
    }

    @Observable final class Appearance {
        var layout = ThemeLayout(expandableRows: true)
    }

    private struct ReturnPath: View {
        let model: BoardModel
        let navigator: Navigator
        let appearance = Appearance()

        var body: some View {
            if navigator.openTaskID == nil {
                BoardContent(model: model, navigator: navigator, projects: [], open: { navigator.open(task: $0) })
                    .environment(\.themeLayout, appearance.layout)
            } else {
                Color.clear
            }
        }
    }

    @Test func changingGroupsOrDisablingTheFeatureDropsThePreviewWithoutARead() {
        let owner = FakeOwnerAPI()
        let model = BoardModel(api: owner, noteRead: { _ in })
        let expansion = model.rowExpansion
        let first = BoardListGroup.Row.ID(group: .label(UUID()), task: UUID())
        let second = BoardListGroup.Row.ID(group: .label(UUID()), task: first.task)
        expansion.setExpanded(true, for: first)
        expansion.setExpanded(true, for: second)
        #expect(expansion.preview(for: first) == nil)
        #expect(expansion.preview(for: second) != nil)
        expansion.reconcile(visible: [first])
        #expect(expansion.preview(for: second) == nil)
        expansion.setExpanded(true, for: first)
        expansion.collapse()
        #expect(expansion.preview(for: first) == nil)
        #expect(owner.calls.isEmpty)
    }
}
