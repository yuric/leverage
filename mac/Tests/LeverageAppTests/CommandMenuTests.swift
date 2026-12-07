import AppKit
import Carbon.HIToolbox
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

@MainActor
@Suite("Command menu")
struct CommandMenuTests {
    private func context(_ rig: ShellRig) -> ScreenContext {
        ScreenContext(owner: rig.owner, feed: EventFeed(owner: rig.owner),
                      health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
    }

    @Test("arrow selection follows the displayed order, even after an item disappears")
    func selection() {
        let first = UUID(), second = UUID(), third = UUID()
        let visible = [first, second, third]
        #expect(KeyboardSelection.moving(from: nil, by: 1, among: visible) == first)
        #expect(KeyboardSelection.moving(from: nil, by: -1, among: visible) == third)
        #expect(KeyboardSelection.moving(from: first, by: 1, among: visible) == second)
        #expect(KeyboardSelection.moving(from: third, by: 1, among: visible) == third)
        #expect(KeyboardSelection.moving(from: second, by: 1, among: [first, third]) == first)
        #expect(KeyboardSelection.moving(from: nil, by: 1, among: [UUID]()) == nil)
    }

    @Test("the blank menu lists open Needs you items oldest first, then screens")
    func blankMenu() async throws {
        let older = NeedsYouFixtures.pastRound(seq: 4)
        let newer = NeedsYouFixtures.pastRound(seq: 9, task: NeedsYouFixtures.otherTaskID)
        let rig = ShellRig()
        rig.owner.script { $0.listInbox = { _, _ in InboxPage(items: [newer, older], nextAfterSeq: 9) } }
        let context = context(rig)
        await context.inbox.catchUp()
        let menu = CommandMenuModel(context: context)
        #expect(Array(menu.entries.prefix(3).map(\.destination)) == [
            .inbox(older.id), .inbox(newer.id), .screen(.board),
        ])
        let newest = try #require(menu.entries.first { $0.destination == .inbox(newer.id) })
        await menu.perform(newest)
        #expect(context.navigator.place == .needsYou)
        #expect(context.navigator.openInboxID == newer.id)
    }

    @Test("a numbered menu option keeps the focused item, revision and amount after the owner changes focus")
    func numberedMenuKeepsOriginalPick() async throws {
        let rig = ShellRig()
        let context = context(rig)
        var first = NeedsYouFixtures.item(.taskBudgetReached, seq: 4)
        first.revision = 3
        first.solutions = [
            InboxSolution(choice: .raiseCap, text: "Raise the cap to $12.", shownValues: ["budget_cap": .number(12)]),
            InboxSolution(choice: .other, text: "Other")
        ]
        let second = NeedsYouFixtures.pastRound(seq: 5)
        let open = Locked([first, second])
        let page = TaskPage(
            task: TaskSummary(id: first.aboutID, title: "Budget task", state: .working, budgetCap: 10, spent: 10),
            reviewerSeatExists: true, asOfSeq: 5)
        rig.owner.script {
            $0.task = { _ in page }
            $0.listInbox = { _, _ in InboxPage(items: open.value, nextAfterSeq: 5) }
            $0.submitSolution = { _, key in .refused(
                Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value, command: .changeTaskCap) }
        }
        context.navigator.open(inboxItem: first.id)
        await context.needsYou.load()
        let menu = CommandMenuModel(context: context)
        let original = try #require(menu.entries.first { $0.title == "1. Raise the cap to $12." })
        #expect(menu.entries.contains { $0.title == "2. Other" })
        menu.query = "cap"
        #expect(menu.entries.contains { $0.id == original.id })
        context.navigator.open(inboxItem: second.id)
        open.value = [second]
        await context.needsYou.load()
        await menu.perform(original)
        #expect(context.needsYou.solutionEditor?.id == first.id)
        context.needsYou.solutionText = "15"
        await context.needsYou.confirmSolution()
        let call = try #require(rig.owner.calls.last { $0.operation == .changeTaskCap })
        #expect(call.path["id"] == first.aboutID.contractString)
        #expect(call.body?["binding"]?["item_id"] == .string(first.id.contractString))
        #expect(call.body?["binding"]?["revision"] == .number(3))
        #expect(call.body?["binding"]?["shown_values"] == .object(["budget_cap": .number(12)]))
        #expect(call.body?["budget_cap"] == .number(15))
        #expect(context.needsYou.failure(for: first.id) != nil)
    }

    @Test("search combines the visible actions and screens with server titles and caps the grouped rows")
    func search() async throws {
        let rig = ShellRig()
        let context = context(rig)
        let projectID = UUID()
        let tasks = (1...18).map { number in
            WorkspaceSearch.Result(kind: .task, id: UUID().contractString, name: "Task \(number)")
        }
        let agent = WorkspaceSearch.Result(kind: .agent, id: UUID().contractString, name: "Task keeper")
        let project = WorkspaceSearch.Result(kind: .project, id: projectID.contractString, name: "Task clearing")
        rig.owner.script {
            $0.searchWorkspace = { _ in WorkspaceSearch(results: [agent, project] + tasks) }
        }
        let menu = CommandMenuModel(context: context)
        menu.query = "  Task "
        await menu.search()
        let entries = menu.entries
        #expect(rig.owner.calls.first { $0.operation == .searchWorkspace }?.path == ["q": "Task"])
        #expect(entries.count == 20)
        #expect(entries.prefix(2).map(\.destination) == [.screen(.board), .addTask])
        #expect(entries.dropFirst(2).prefix(2).map(\.group) == [.agent, .project])
        #expect(entries.suffix(16).map(\.title) == tasks.prefix(16).map(\.name))
        let row = try #require(entries.first { $0.group == .project })
        await menu.perform(row)
        #expect(context.navigator.place == .board)
        #expect(context.navigator.boardFilter.projectID == projectID)
    }

    @Test("a one-letter query reserves a row for every matching kind before filling the menu")
    func searchKeepsEveryKind() async throws {
        let rig = ShellRig()
        let context = context(rig)
        let tasks = (1...16).map { number in
            WorkspaceSearch.Result(kind: .task, id: UUID().contractString, name: "Task \(number)")
        }
        let project = WorkspaceSearch.Result(kind: .project, id: UUID().contractString, name: "A project")
        let view = WorkspaceSearch.Result(kind: .view, id: UUID().contractString, name: "A saved view")
        let label = WorkspaceSearch.Result(kind: .label, id: UUID().contractString, name: "A label")
        let agent = WorkspaceSearch.Result(kind: .agent, id: UUID().contractString, name: "An agent")
        let otherKinds = [project, view, label, agent]
        rig.owner.script { $0.searchWorkspace = { _ in WorkspaceSearch(results: tasks + otherKinds) } }

        let menu = CommandMenuModel(context: context)
        menu.query = "a"
        let local = menu.entries
        #expect(local.contains { $0.group == .screen })
        #expect(local.contains { $0.group == .action })
        await menu.search()
        let entries = menu.entries
        #expect(entries.count == 20)
        let remainingTasks = tasks.prefix(20 - local.count - otherKinds.count)
        #expect(entries.map(\.title) == local.map(\.title) + remainingTasks.map(\.name) + otherKinds.map(\.name))
        #expect(entries.suffix(4).map(\.group) == [.project, .view, .label, .agent])
        #expect(Set(entries.map(\.id)).count == 20)

        context.navigator.show(.activity)
        await menu.perform(try #require(entries.first { $0.destination == .view(UUID(uuidString: view.id)!) }))
        #expect(context.navigator.place == .board)
        #expect(context.navigator.savedViewID?.contractString == view.id)
        await menu.perform(try #require(entries.first { $0.destination == .label(UUID(uuidString: label.id)!) }))
        #expect(context.navigator.place == .board)
        #expect(context.navigator.savedViewID == nil)
        #expect(context.navigator.boardFilter.options.labelIDs.map(\.contractString) == [label.id])
    }

    @Test("typing matches an eligible action on the selected card and a task returned by the server")
    func searchesTaskAction() async {
        let rig = ShellRig()
        let context = context(rig)
        let selected = UUID(), match = UUID()
        rig.owner.script {
            $0.board = { Board(tasks: [
                BoardTask(task: TaskSummary(id: selected, title: "Example task", state: .ready)),
            ], asOfSeq: 10, reviewerSeatExists: true) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 10) }
            $0.task = { id in
                TaskPage(task: TaskSummary(id: id, title: "Example task", state: .ready),
                         reviewerSeatExists: true, asOfSeq: 10)
            }
            $0.searchWorkspace = { _ in
                WorkspaceSearch(results: [.init(kind: .task, id: match.contractString, name: "Pause data processing")])
            }
        }
        await context.board.load()
        #expect(context.navigateRows(keyCode: kVK_DownArrow))
        let menu = CommandMenuModel(context: context)
        await menu.readTask()
        menu.query = "pause"
        await menu.search()
        #expect(menu.entries.map(\.destination) == [.taskAction(.hold), .task(match)])
        menu.query = "pause "
        #expect(menu.entries.map(\.destination) == [.taskAction(.hold), .task(match)])
    }

    @Test("a search-opened task offers its own actions on its page and never behind a Board filter")
    func searchOpenOutsideBoardFilter() async throws {
        let rig = ShellRig()
        let context = context(rig)
        let projectA = UUID(), projectB = UUID()
        let inside = TaskSummary(id: UUID(), projectID: projectA, title: "Inside project", state: .ready)
        let outside = TaskSummary(id: UUID(), projectID: projectB, title: "Outside project", state: .working)
        rig.owner.script {
            $0.board = { Board(tasks: [BoardTask(task: inside), BoardTask(task: outside)],
                                asOfSeq: 10, reviewerSeatExists: true) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 10) }
            $0.task = { _ in TaskPage(task: outside, reviewerSeatExists: true, asOfSeq: 10) }
            $0.searchWorkspace = { _ in
                WorkspaceSearch(results: [.init(kind: .task, id: outside.id.contractString, name: outside.title)])
            }
        }
        await context.board.load()
        context.navigator.selectProject(projectA)
        let search = CommandMenuModel(context: context)
        search.query = outside.title
        await search.search()
        await search.perform(try #require(search.entries.first))
        #expect(context.navigator.openTaskID == outside.id)
        await context.taskPageModel(for: outside.id).load()
        let pageMenu = CommandMenuModel(context: context)
        #expect(pageMenu.entries.contains { $0.destination == .taskAction(.hold) })
        #expect(pageMenu.entries.contains { $0.destination == .taskAction(.cancel) })

        context.navigator.closeTask()
        #expect(context.navigator.boardFilter.projectID == projectA)
        #expect(context.board.visibleTaskIDs(matching: context.navigator.boardFilter) == [inside.id])
        let boardMenu = CommandMenuModel(context: context)
        #expect(!boardMenu.entries.contains { $0.destination == .openSelectedTask })
        #expect(!boardMenu.entries.contains { $0.destination == .taskAction(.hold) })
        #expect(!boardMenu.entries.contains { $0.destination == .taskAction(.cancel) })

        _ = NSApplication.shared
        let host = NSHostingView(rootView: BoardContent(
            model: context.board, navigator: context.navigator, projects: [], open: { _ in }))
        let window = NSWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 880, height: 580), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderInWithoutAnimation()
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        #expect(await ShellFixtures.eventually(timeout: .seconds(2)) {
            context.navigator.selectedBoardTaskID == nil
        })
    }

    @Test("the menu binds the oldest inbox item after the selected page first arrives")
    func inboxOnDelayedPage() async throws {
        let rig = ShellRig()
        let context = context(rig)
        let task = TaskSummary(id: UUID(), title: "An example", state: .working)
        let older = NeedsYouFixtures.pastRound(seq: 4, task: task.id)
        let newer = NeedsYouFixtures.pastRound(seq: 9, task: task.id)
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        rig.owner.script {
            $0.task = { _ in
                started.continuation.finish()
                for await _ in release.stream {}
                return TaskPage(task: task, inboxItems: [newer, older], reviewerSeatExists: true, asOfSeq: 9)
            }
        }
        context.navigator.open(task: task.id)
        let page = context.taskPageModel(for: task.id)
        let read = Task { await page.load() }
        for await _ in started.stream {}
        let menu = CommandMenuModel(context: context)
        #expect(!menu.entries.contains { $0.destination == .taskInbox(older.id) })
        await menu.readTask()
        release.continuation.finish()
        await read.value
        #expect(menu.entries.contains { $0.destination == .taskInbox(older.id) })
        #expect(!menu.entries.contains { $0.destination == .taskInbox(newer.id) })

        rig.owner.script {
            $0.task = { _ in TaskPage(task: task, inboxItems: [newer], reviewerSeatExists: true, asOfSeq: 10) }
        }
        await page.load()
        #expect(!menu.entries.contains { $0.destination == .taskInbox(older.id) })
        #expect(!menu.entries.contains { $0.destination == .taskInbox(newer.id) })
    }

    @Test("the menu leaves setup in place until the owner chooses another screen")
    func setupState() async throws {
        let rig = ShellRig()
        let context = context(rig)
        rig.owner.script {
            $0.board = { Board(tasks: [], asOfSeq: 0, reviewerSeatExists: false) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 0) }
            $0.credentials = { CredentialsList(credentials: [], asOfSeq: 0) }
            $0.searchWorkspace = { _ in WorkspaceSearch(results: []) }
        }
        SetupFixtures.answerHistory(rig.owner, SetupFixtures.newWorkspaceLog)
        await context.setup.load()
        #expect(context.setup.presentation == .assistant)
        let menu = CommandMenuModel(context: context)
        menu.query = "Add task"
        await menu.search()
        #expect(context.setup.presentation == .assistant)
        try await menu.perform(#require(menu.entries.first { $0.destination == .addTask }))
        #expect(context.setup.presentation == .assistant)
        #expect(context.navigator.isAddTaskPresented)
        context.navigator.isAddTaskPresented = false
        menu.query = ""
        try await menu.perform(#require(menu.entries.first { $0.destination == .screen(.agents) }))
        #expect(context.setup.presentation == .checklist)
        #expect(context.navigator.place == .agents)
    }

    @Test("arrows and Return use the visible Board and Needs you order")
    func screenKeys() async {
        let rig = ShellRig()
        let context = context(rig)
        let first = UUID(), second = UUID(), project = UUID()
        let older = NeedsYouFixtures.pastRound(seq: 4)
        let newer = NeedsYouFixtures.pastRound(seq: 9, task: NeedsYouFixtures.otherTaskID)
        rig.owner.script {
            $0.board = { Board(tasks: [
                BoardTask(task: TaskSummary(id: first, projectID: project, title: "One", state: .ready)),
                BoardTask(task: TaskSummary(id: second, title: "Two", state: .working)),
            ], asOfSeq: 9, reviewerSeatExists: true) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 9) }
            $0.credentials = { CredentialsList(credentials: [], asOfSeq: 9) }
            $0.listInbox = { _, _ in InboxPage(items: [older, newer], nextAfterSeq: 9) }
        }
        await context.board.load()
        context.navigator.selectProject(project)
        #expect(context.navigateRows(keyCode: kVK_DownArrow))
        #expect(context.navigator.selectedBoardTaskID == first)
        #expect(context.navigateRows(keyCode: kVK_DownArrow))
        #expect(context.navigator.selectedBoardTaskID == first)
        #expect(context.navigateRows(keyCode: kVK_Return))
        #expect(context.navigator.openTaskID == first)

        context.navigator.show(.needsYou)
        await context.needsYou.load()
        #expect(context.navigateRows(keyCode: kVK_UpArrow))
        #expect(context.navigator.selectedInboxID == newer.id)
        #expect(context.navigateRows(keyCode: kVK_UpArrow))
        #expect(context.navigator.selectedInboxID == older.id)
        #expect(context.navigateRows(keyCode: kVK_Return))
        #expect(context.navigator.openInboxID == older.id)
    }

    @Test("cancel from the menu binds the original task and the page retries the same key")
    func cancelsOriginalTask() async throws {
        let rig = ShellRig()
        let context = context(rig)
        let original = UUID(), other = UUID()
        rig.owner.script {
            $0.task = { id in
                TaskPage(task: TaskSummary(id: id, title: "Example task", state: .working),
                         reviewerSeatExists: true, asOfSeq: 10)
            }
            $0.cancelTask = { _, _ in throw URLError(.timedOut) }
        }
        context.navigator.open(task: original)
        let page = context.taskPageModel(for: original)
        await page.load()
        let menu = CommandMenuModel(context: context)
        context.navigator.open(task: other)
        let action = try #require(menu.entries.first { $0.destination == .taskAction(.cancel) })
        await menu.perform(action)
        #expect(context.navigator.openTaskID == original)
        #expect(context.taskPageModel(for: original) === page)
        #expect(page.isConfirmingCancel)
        #expect(rig.owner.calls.filter { $0.operation == .cancelTask }.isEmpty)

        await page.confirmCancel()
        await page.perform(.cancel)
        #expect(page.isConfirmingCancel)
        await page.confirmCancel()
        let calls = rig.owner.calls.filter { $0.operation == .cancelTask }
        #expect(calls.count == 2)
        #expect(calls.map(\.path) == Array(repeating: ["id": original.contractString], count: 2))
        #expect(calls.first?.key == calls.last?.key)
    }

    @Test("native list arrows visit each label group row and Return opens its task")
    func nativeListKeyboard() async throws {
        _ = NSApplication.shared
        let rig = ShellRig()
        let context = context(rig)
        let labelA = WorkspaceLabel(id: UUID(), name: "A", colour: .blue)
        let labelB = WorkspaceLabel(id: UUID(), name: "B", colour: .green)
        let task = TaskSummary(id: UUID(), title: "Draft the report", state: .ready)
        let other = TaskSummary(id: UUID(), title: "Other task", state: .working)
        rig.owner.script {
            $0.board = { Board(tasks: [BoardTask(task: task, labels: [labelA, labelB]), BoardTask(task: other)],
                                asOfSeq: 1, reviewerSeatExists: true) }
            $0.seats = { .init(seats: [], asOfSeq: 1) }
        }
        await context.board.load()
        context.navigator.boardLayout = .list
        context.navigator.boardGrouping = .label
        let host = NSHostingView(rootView: CommandMenuHost(context: context) {
            BoardContent(model: context.board, navigator: context.navigator, projects: [], open: {
                context.navigator.open(task: $0)
            }).environment(context)
        })
        let window = CommandMenuTestWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 880, height: 580), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderInWithoutAnimation()
        window.makeKey()
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        window.makeFirstResponder(nil)
        let monitor = try #require(descendant(MainWindowKeyMonitor.self, in: host))
        let down = try key("↓", code: kVK_DownArrow, in: window)
        #expect(monitor.route(down))
        #expect(context.navigator.selectedListRowID == .init(group: .label(labelA.id), task: task.id))
        #expect(monitor.route(down))
        #expect(context.navigator.selectedListRowID == .init(group: .label(labelB.id), task: task.id))
        #expect(context.focusedTaskID == task.id)
        #expect(monitor.route(try key("\r", code: kVK_Return, in: window)))
        #expect(context.navigator.openTaskID == task.id)
    }

    @Test("named delegation and Set labels bind the task selected in the list")
    func listActionsKeepSelectedTask() async throws {
        let rig = ShellRig()
        let context = context(rig)
        let seat = NamedSeat(id: UUID(), name: "The task agent")
        let selected = TaskSummary(id: UUID(), title: "First task", state: .ready)
        let other = TaskSummary(id: UUID(), title: "Other task", state: .ready)
        let delegation = TaskDelegation(canClear: false, choices: [seat])
        rig.owner.script {
            $0.board = { .init(tasks: [BoardTask(task: selected), BoardTask(task: other)],
                               asOfSeq: 1, reviewerSeatExists: true) }
            $0.seats = { .init(seats: [], asOfSeq: 1) }
            $0.task = { id in
                TaskPage(task: id == selected.id ? selected : other, reviewerSeatExists: true, asOfSeq: 1,
                         delegation: delegation)
            }
            $0.setDelegate = { _, _, key in TaskScreenFixtures.plain(.setDelegate, key: key) }
        }
        await context.board.load()
        context.navigator.boardLayout = .list
        context.navigator.selectListRow(.init(group: .all, task: selected.id))
        let menu = CommandMenuModel(context: context)
        await menu.readTask()
        let delegate = try #require(menu.entries.first { $0.destination == .delegateTo(seat.id) })
        #expect(delegate.title == "Delegate to The task agent")
        let labels = try #require(menu.entries.first { $0.destination == .taskAction(.setLabels) })
        context.navigator.selectListRow(.init(group: .all, task: other.id))
        await menu.perform(delegate)
        let write = try #require(rig.owner.calls.last { $0.operation == .setDelegate })
        #expect(write.path["id"] == selected.id.contractString)
        #expect(write.body?["delegate_seat_id"] == .string(seat.id.contractString))
        await menu.perform(labels)
        #expect(context.navigator.openTaskID == selected.id)
        #expect(context.taskPageModel(for: selected.id).showsLabelPicker)
    }

    @Test("Command-K and Command-F focus an accepting AppKit editor within 100 ms", arguments: ["k", "f"])
    func nativeEditorLatency(letter: String) async throws {
        let application = NSApplication.shared
        let rig = ShellRig()
        let visibleTask = UUID()
        rig.owner.script {
            $0.searchWorkspace = { _ in WorkspaceSearch(results: []) }
            $0.board = { Board(tasks: [
                BoardTask(task: TaskSummary(id: visibleTask, title: "Available task", state: .ready)),
            ], asOfSeq: 1, reviewerSeatExists: true) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 1) }
        }
        let context = context(rig)
        await context.board.load()
        let underlying = NSTextField()
        let underlyingControl = BackgroundKeyboardControl()
        let host = NSHostingView(rootView: CommandMenuHost(context: context) {
            VStack {
                TestNativeView(view: underlying)
                TestNativeView(view: underlyingControl)
            }
            .frame(width: 880, height: 580)
        })
        let window = CommandMenuTestWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 880, height: 580), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderInWithoutAnimation()
        window.makeKey()
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let monitor = try #require(descendant(MainWindowKeyMonitor.self, in: host))
        let field = try #require(descendant(CommandMenuTextField.self, in: host))
        try #require(window.makeFirstResponder(underlying))
        #expect(field.currentEditor() == nil)
        #expect(!monitor.route(try key("↓", code: kVK_DownArrow, in: window)))
        #expect(context.navigator.selectedBoardTaskID == nil)
        let code = letter == "k" ? kVK_ANSI_K : kVK_ANSI_F
        let down = try key(letter, code: code, modifiers: .command, in: window)
        let pressed = ContinuousClock.now
        application.sendEvent(down)
        while ContinuousClock.now - pressed < .milliseconds(100) {
            if let editor = field.currentEditor(), window.firstResponder === editor { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let ready = ContinuousClock.now - pressed
        let editor = try #require(field.currentEditor())
        #expect(window.firstResponder === editor)
        print("Command-\(letter.uppercased()) to native input: \(ready)")
        #expect(ready <= .milliseconds(100))

        let tab = try key("\t", code: kVK_Tab, in: window)
        let backTab = try key("\t", code: kVK_Tab, modifiers: .shift, in: window)
        #expect(window.makeFirstResponder(underlying))
        application.sendEvent(tab)
        try #require(field.currentEditor() != nil)
        #expect(window.makeFirstResponder(underlyingControl))
        application.sendEvent(backTab)
        try #require(field.currentEditor() != nil)
        #expect(window.firstResponder === field.currentEditor())
        window.sendEvent(try key("x", code: kVK_ANSI_X, in: window))
        #expect(editor.string == "x")
        #expect(await ShellFixtures.eventually {
            rig.owner.calls.contains { $0.operation == .searchWorkspace && $0.path == ["q": "x"] }
        })

        #expect(window.makeFirstResponder(underlyingControl))
        let space = try key(" ", code: kVK_Space, in: window)
        if !monitor.route(space) { window.sendEvent(space) }
        #expect(underlying.stringValue.isEmpty)
        #expect(!underlyingControl.activated)
        #expect((field.currentEditor()?.string) == "x ")
        #expect(window.makeFirstResponder(underlyingControl))
        application.sendEvent(try key("\u{1b}", code: kVK_Escape, in: window))
        #expect(field.currentEditor() == nil)
        #expect(window.firstResponder === underlying.currentEditor())

        window.makeFirstResponder(nil)
        let downArrow = try key("↓", code: kVK_DownArrow, in: window)
        #expect(monitor.route(downArrow))
        #expect(context.navigator.selectedBoardTaskID == visibleTask)
        context.navigator.selectedBoardTaskID = nil

        window.simulateKey(false)
        #expect(await ShellFixtures.eventually { !monitor.shortcutsAreAvailable })
        #expect(!monitor.route(downArrow))
        #expect(!monitor.route(down))
        _ = monitor.handle?(down, window)
        #expect(field.currentEditor() == nil)
        window.simulateKey(true)
        #expect(await ShellFixtures.eventually { monitor.shortcutsAreAvailable })

        let sheet = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 220, height: 80), styleMask: [.titled],
            backing: .buffered, defer: false)
        let sheetField = NSTextField(frame: CGRect(x: 12, y: 12, width: 196, height: 24))
        sheet.contentView?.addSubview(sheetField)
        window.beginSheet(sheet, completionHandler: nil)
        #expect(window.attachedSheet === sheet)
        #expect(await ShellFixtures.eventually { !monitor.shortcutsAreAvailable })
        #expect(!monitor.route(downArrow))
        #expect(context.navigator.selectedBoardTaskID == nil)
        try #require(sheet.makeFirstResponder(sheetField))
        let sheetEditor = try #require(sheetField.currentEditor())
        _ = monitor.handle?(down, window)
        application.sendEvent(try key(letter, code: code, modifiers: .command, in: sheet))
        sheet.sendEvent(try key("x", code: kVK_ANSI_X, in: sheet))
        #expect(sheet.firstResponder === sheetEditor)
        #expect(sheetEditor.string == "x")
        #expect(field.currentEditor() == nil)
        window.endSheet(sheet)
        #expect(await ShellFixtures.eventually { window.attachedSheet == nil })
        #expect(await ShellFixtures.eventually { monitor.shortcutsAreAvailable })

        application.sendEvent(try key("n", code: kVK_ANSI_N, modifiers: .command, in: window))
        #expect(context.navigator.isAddTaskPresented)
        #expect(!monitor.route(downArrow))
    }

    private func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { descendant(type, in: $0) }.first
    }

    private func key(
        _ character: String, code: Int, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: character, charactersIgnoringModifiers: character,
            isARepeat: false, keyCode: UInt16(code)))
    }
}

private struct TestNativeView<View: NSView>: NSViewRepresentable {
    let view: View

    func makeNSView(context: Context) -> View { view }
    func updateNSView(_ view: View, context: Context) {}
}

private final class BackgroundKeyboardControl: NSView {
    private(set) var activated = false
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if Int(event.keyCode) == kVK_Space { activated = true }
    }
}

/// Swift test also runs with the screen locked. Only the key window status
/// is supplied by the test; the event routing, sheet and editors are AppKit.
private final class CommandMenuTestWindow: NSWindow {
    private var testIsKey = true
    override var isKeyWindow: Bool { testIsKey }

    func simulateKey(_ isKey: Bool) {
        testIsKey = isKey
        NotificationCenter.default.post(
            name: isKey ? NSWindow.didBecomeKeyNotification : NSWindow.didResignKeyNotification, object: self)
    }
}
