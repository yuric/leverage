import AppKit
import Carbon.HIToolbox
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

@MainActor
@Suite("Task page presentations")
struct TaskPagePresentationTests {
    private func context(_ rig: ShellRig) -> ScreenContext {
        ScreenContext(owner: rig.owner, feed: EventFeed(owner: rig.owner),
                      health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
    }

    @Test("reopening a task starts with a fresh confirmation, sheets, and draft")
    func reopeningTask() async {
        let rig = ShellRig()
        let id = UUID()
        let title = "A saved draft"
        let saved = Locked(TaskSummary(id: id, title: title, state: .ready))
        rig.owner.script { $0.task = { _ in TaskScreenFixtures.page(saved.value) } }
        let context = context(rig)
        defer { context.feed.stop() }

        context.navigator.open(task: id)
        let first = context.taskPageModel(for: id)
        await first.load()
        first.askToCancel()
        first.beginChangingSettings()
        first.beginEditing()
        first.editor?.draft.title = "An unsaved edit"
        first.commentText = "An unsent comment"
        first.selectedHistory = .activity
        #expect(first.isConfirmingCancel)
        #expect(first.settings != nil)
        #expect(first.editor?.draft.title == "An unsaved edit")
        #expect(context.taskPageModel(for: id) === first)

        context.navigator.closeTask()
        context.navigator.open(task: id)
        let reopened = context.taskPageModel(for: id)
        await reopened.load()
        #expect(reopened !== first)
        #expect(!reopened.isConfirmingCancel)
        #expect(reopened.settings == nil)
        #expect(reopened.editor == nil)
        #expect(reopened.commentText.isEmpty)
        #expect(reopened.selectedHistory == .comments)

        saved.value = TaskSummary(id: id, title: title, state: .backlog)
        await reopened.load()
        reopened.draft.title = "An unsaved Backlog draft"
        context.navigator.closeTask()
        context.navigator.open(task: id)
        let backlog = context.taskPageModel(for: id)
        await backlog.load()
        #expect(backlog.draft.title == title)
    }

    @Test("moving the board selection fetches only the task selected when the menu opens")
    func readsSelectedTaskWhenMenuOpens() async throws {
        let rig = ShellRig()
        let first = TaskSummary(id: UUID(), title: "First task", state: .ready)
        let second = TaskSummary(id: UUID(), title: "Second task", state: .ready)
        let cards = [first, second]
        rig.owner.script {
            $0.board = { Board(tasks: cards.map { BoardTask(task: $0) }, asOfSeq: 10, reviewerSeatExists: true) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 10) }
            $0.task = { id in TaskScreenFixtures.page(cards.first { $0.id == id } ?? first) }
        }
        let context = context(rig)
        let window = host(BoardView().environment(context))
        defer {
            window.close()
            context.feed.stop()
        }

        #expect(await ShellFixtures.eventually(timeout: .seconds(2)) { context.board.state == .loaded })
        #expect(context.navigateRows(keyCode: kVK_DownArrow))
        await Task.yield()
        #expect(context.navigateRows(keyCode: kVK_DownArrow))
        let selected = try #require(context.focusedTaskID)
        let menu = CommandMenuModel(context: context)
        #expect(context.navigateRows(keyCode: kVK_UpArrow))
        #expect(context.focusedTaskID != selected)
        await menu.readTask()
        let call = try #require(rig.owner.calls.first { $0.operation == .getTask })
        #expect(call.path.values.contains(selected.contractString))
        #expect(rig.owner.calls.filter { $0.operation == .getTask }.count == 1)
        let entry = try #require(menu.entries.first { $0.destination == .openSelectedTask })
        await menu.perform(entry)
        #expect(context.navigator.openTaskID == selected)
        #expect(context.taskPageModel(for: selected).page?.task.id == selected)
    }

    @Test("the page takes over the menu's first read when the menu closes mid-read")
    func adoptsMenuRead() async throws {
        let rig = ShellRig()
        let task = TaskSummary(id: UUID(), title: "A selected task", state: .ready)
        let release = Locked(false)
        rig.owner.script {
            $0.board = { Board(tasks: [BoardTask(task: task)], asOfSeq: 10, reviewerSeatExists: true) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 10) }
            $0.task = { _ in
                while !release.value { try await Task.sleep(for: .milliseconds(1)) }
                try Task.checkCancellation()
                return TaskScreenFixtures.page(task)
            }
        }
        let context = context(rig)
        defer { context.feed.stop() }
        await context.board.load()
        #expect(context.navigateRows(keyCode: kVK_DownArrow))
        let menu = CommandMenuModel(context: context)
        let entry = try #require(menu.entries.first { $0.destination == .openSelectedTask })
        let read = Task { await menu.readTask() }
        defer { release.value = true }
        #expect(await ShellFixtures.eventually(timeout: .seconds(2)) {
            rig.owner.calls.contains { $0.operation == .getTask }
        })

        read.cancel()
        await menu.perform(entry)
        let page = context.taskPageModel(for: task.id)
        let presenting = AsyncStream<Void>.makeStream()
        let pageRead = Task {
            presenting.continuation.finish()
            await page.loadOnPresentation()
        }
        for await _ in presenting.stream {}
        release.value = true
        await read.value
        await pageRead.value
        #expect(page.page?.task.id == task.id)
        #expect(rig.owner.calls.filter { $0.operation == .getTask }.count == 1)
    }

    @Test("the real page refreshes the selected task and keeps the menu's confirmation")
    func refreshesOnPresentation() async throws {
        let rig = ShellRig()
        let id = UUID()
        let title = Locked("The title when the menu opened")
        rig.owner.script {
            $0.board = {
                Board(tasks: [BoardTask(task: TaskSummary(id: id, title: title.value, state: .ready))],
                      asOfSeq: 10, reviewerSeatExists: true)
            }
            $0.seats = { SeatsList(seats: [], asOfSeq: 10) }
            $0.task = { _ in TaskScreenFixtures.page(TaskSummary(id: id, title: title.value, state: .ready)) }
        }
        let context = context(rig)
        defer { context.feed.stop() }
        await context.board.load()
        #expect(context.navigateRows(keyCode: kVK_DownArrow))
        let menu = CommandMenuModel(context: context)
        await menu.readTask()
        let cancel = try #require(menu.entries.first { $0.destination == .taskAction(.cancel) })

        title.value = "The current title"
        await menu.perform(cancel)
        let page = context.taskPageModel(for: id)
        await page.loadOnPresentation()

        #expect(page.title == title.value)
        #expect(page.isConfirmingCancel)
        #expect(rig.owner.calls.filter { $0.operation == .getTask }.count == 2)
        #expect(rig.owner.calls.filter { $0.operation == .cancelTask }.isEmpty)
    }

    @Test("the menu and button share command retry state on an open page")
    func sharesLivePageRetryKey() async throws {
        let rig = ShellRig()
        let task = TaskSummary(id: UUID(), title: "A task to pause", state: .working)
        rig.owner.script {
            $0.task = { _ in TaskScreenFixtures.page(task) }
            $0.holdTask = { _, _ in throw URLError(.timedOut) }
        }
        let context = context(rig)
        defer { context.feed.stop() }
        context.navigator.open(task: task.id)
        let live = context.taskPageModel(for: task.id)
        await live.load()
        await live.perform(.hold)

        let menu = CommandMenuModel(context: context)
        await menu.readTask()
        let entry = try #require(menu.entries.first { $0.destination == .taskAction(.hold) })
        await menu.perform(entry)

        #expect(context.taskPageModel(for: task.id) === live)
        #expect(rig.owner.calls.filter { $0.operation == .getTask }.count == 1)
        let retries = rig.owner.calls.filter { $0.operation == .holdTask }
        #expect(retries.count == 2)
        #expect(retries.first?.key != nil)
        #expect(retries.first?.key == retries.last?.key)
        #expect(retries.map(\.path) == Array(repeating: ["id": task.id.contractString], count: 2))
    }

    private func host(_ view: some View) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 880, height: 580), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderInWithoutAnimation()
        return window
    }
}
