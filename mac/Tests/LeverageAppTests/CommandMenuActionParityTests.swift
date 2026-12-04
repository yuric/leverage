import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

/// "Every menu action runs the same command as its button" (Directing, Command menu). For each menu entry
/// that has a button elsewhere in the app, the entry and the real, mounted button are each used on a fresh
/// rig and must leave the same write (operation, path, body, a retry key) or the same navigation.
/// `CommandMenuItemOptionTests` holds the numbered options of Needs you items.
@MainActor
@Suite("Command menu action parity")
struct CommandMenuActionParityTests {
    enum Route: String, Sendable { case menu, button }

    // MARK: shared

    private nonisolated static let taskID = UUID(uuidString: "a4a4a4a4-4444-4444-8444-a4a4a4a4a4a4")!
    private nonisolated static let seat = NamedSeat(id: UUID(uuidString: "a5a5a5a5-5555-4555-8555-a5a5a5a5a5a5")!, name: "Claude")
    private nonisolated static let tagID = UUID(uuidString: "a6a6a6a6-6666-4666-8666-a6a6a6a6a6a6")!

    /// What one write left: everything but the retry key's value, which is new on every call.
    struct Sent: Equatable, CustomStringConvertible {
        let operation: ContractOperation
        let path: [String: String]
        let body: JSONValue?
        let hasKey: Bool
        init(_ call: FakeCall) {
            operation = call.operation
            path = call.path
            body = call.body
            hasKey = call.key != nil
        }
        var description: String { "\(operation) \(path) \(String(describing: body)) key:\(hasKey)" }
    }

    private static func tag(kind: String, revision: Int) throws -> OwnerTaskTag {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(OwnerTaskTag.self, from: Data("""
            {"tag":{"id":"\(tagID)","task_id":"\(taskID)","kind":"\(kind)","state":"open","revision":\(revision),
            "statement":"Sample statement","added_by_kind":"owner","added_at":"2026-12-01T00:00:00Z"},
            "related_task":null,"source_task":{"title":"Example task","state":"backlog"}}
            """.utf8))
    }

    private static func backlog(delegate: TaskDelegation? = nil, tagKind: String? = nil) throws -> TaskPage {
        var page = TaskPage(
            task: TaskScreenFixtures.summary(.backlog, id: taskID, title: "Example task"), reviewerSeatExists: true,
            asOfSeq: 5, delegation: delegate)
        if let tagKind { page.tags = [try tag(kind: tagKind, revision: 7)] }
        return page
    }

    private nonisolated static func command(for action: OwnerTagAction) -> CommandName {
        switch action {
        case .add: .addTag
        case .change: .changeTag
        case .resolve: .resolveTag
        case .remove: .removeTag
        case .offerAgain: .offerBlockedTaskAgain
        }
    }

    private static func textFields(in view: NSView) -> [NSTextField] {
        ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap { textFields(in: $0) }
    }

    /// A fresh rig with the task's page mounted and drawn, the way the owner has it open when choosing.
    @MainActor
    final class TaskRig {
        let rig = ShellRig()
        let context: ScreenContext
        let window: ProbeWindow
        let host: NSHostingView<AnyView>
        let model: TaskPageModel

        init(page: TaskPage) async throws {
            rig.owner.script {
                $0.task = { _ in page }
                $0.holdTask = { _, key in TaskScreenFixtures.plain(.hold, key: key) }
                $0.resumeTask = { _, key in TaskScreenFixtures.plain(.resume, key: key) }
                $0.setDelegate = { _, _, key in TaskScreenFixtures.plain(.setDelegate, key: key) }
                $0.clearDelegate = { _, key in TaskScreenFixtures.plain(.clearDelegate, key: key) }
                $0.setTaskLabels = { _, _, key in TaskScreenFixtures.plain(.setTaskLabels, key: key) }
                $0.labels = { LabelsList(labels: []) }
                $0.updateTag = { _, action, key in TaskScreenFixtures.plain(CommandMenuActionParityTests.command(for: action), key: key) }
                $0.draftContract = { _, key in
                    .completed(DraftContractResult(jobID: UUID()), key: key.value, command: .draftContract)
                }
            }
            context = ScreenContext(
                owner: rig.owner, feed: EventFeed(owner: rig.owner),
                health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
            context.navigator.open(task: CommandMenuActionParityTests.taskID)
            (window, host) = ProbeWindow.host(AnyView(TaskPageView().environment(context)), width: 900, height: 900)
            model = context.taskPageModel(for: CommandMenuActionParityTests.taskID)
            let drawn = await ShellFixtures.eventually(timeout: .seconds(5)) { [self] in
                host.layoutSubtreeIfNeeded()
                return model.page != nil && AXProbe.contains("Example task", in: host)
            }
            try #require(drawn, "the task page is drawn")
        }

        func close() {
            window.sheets.forEach { window.endSheet($0) }
            window.contentView = nil
            window.close()
            context.feed.stop()
        }

        var writes: [FakeCall] { rig.owner.calls.filter { $0.operation.method == .post } }

        func menu(_ destination: CommandMenuEntry.Destination) async throws {
            let menu = CommandMenuModel(context: context)
            let entry = try #require(menu.entries.first { $0.destination == destination }, "\(destination)")
            await menu.perform(entry)
        }

        /// Presses the mounted control labelled `label`, waiting for it to be drawn and enabled.
        func press(_ label: String, in root: NSObject? = nil) async throws {
            var found: NSObject?
            let drawn = await ShellFixtures.eventually(timeout: .seconds(5)) { [self] in
                host.layoutSubtreeIfNeeded()
                found = AXProbe.control(label, in: root ?? host).flatMap { AXProbe.isEnabled($0) ? $0 : nil }
                return found != nil
            }
            try #require(drawn, "the button \"\(label)\" is on the page")
            #expect(AXProbe.press(try #require(found)))
        }

        /// The sheet the page presents, once it shows `title`.
        func sheet(titled title: String) async throws -> NSView {
            let shown = await ShellFixtures.eventually(timeout: .seconds(5)) { [self] in
                host.layoutSubtreeIfNeeded()
                return window.attachedSheet?.contentView.map { AXProbe.texts(in: $0).contains(title) } == true
            }
            try #require(shown, "the page presents its \(title) sheet")
            return try #require(window.attachedSheet?.contentView)
        }

        func awaitWrite() async throws -> FakeCall {
            let wrote = await ShellFixtures.eventually(timeout: .seconds(5)) { [self] in !writes.isEmpty }
            try #require(wrote, "a write was sent")
            let idle = await ShellFixtures.eventually(timeout: .seconds(5)) { [self] in !model.isBusy }
            #expect(idle)
            try #require(writes.count == 1, "exactly one write: \(writes.map(\.operation))")
            return writes[0]
        }
    }

    // MARK: writes

    enum Write: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case pause, `continue`, draftTheDetails, clearDelegate, delegateToAgent
        case addTag, changeTagKind, removeTag, resolveTag, setLabels
        var testDescription: String { rawValue }
    }

    /// Carries out `write` through `route` on a fresh rig and returns the one write that left.
    private func sent(_ write: Write, via route: Route) async throws -> Sent {
        let seat = Self.seat
        let page: TaskPage = switch write {
        case .continue:
            TaskScreenFixtures.page(
                TaskScreenFixtures.summary(.working, id: Self.taskID, title: "Example task"),
                holds: [TaskScreenFixtures.hold(.ownerHold, taskID: Self.taskID)])
        case .clearDelegate: try Self.backlog(delegate: TaskDelegation(seat: seat, canClear: true, choices: [seat]))
        case .delegateToAgent: try Self.backlog(delegate: TaskDelegation(seat: nil, canClear: false, choices: [seat]))
        case .addTag: try Self.backlog(tagKind: "warning")
        case .changeTagKind, .removeTag: try Self.backlog(tagKind: "warning")
        case .resolveTag: try Self.backlog(tagKind: "blocked")
        default: try Self.backlog()
        }
        let rig = try await TaskRig(page: page)
        defer { rig.close() }
        let action: TaskPageCommand? = switch write {
        case .addTag: .addTag
        case .changeTagKind: .changeTag
        case .removeTag: .removeTag
        case .resolveTag: .resolveTag
        default: nil
        }

        switch (write, route) {
        case (.pause, .menu): try await rig.menu(.taskAction(.hold))
        case (.pause, .button): try await rig.press(TaskPageCopy.pauseTask.text)
        case (.continue, .menu): try await rig.menu(.taskAction(.resume))
        case (.continue, .button): try await rig.press(TaskPageCopy.continueTask.text)
        case (.draftTheDetails, .menu): try await rig.menu(.taskAction(.draftContract))
        case (.draftTheDetails, .button): try await rig.press(TaskPageCopy.draftDetails.text)
        case (.clearDelegate, .menu): try await rig.menu(.taskAction(.clearDelegate))
        case (.clearDelegate, .button): try await rig.press(ChatCopy.clearDelegate.text)
        case (.delegateToAgent, .menu): try await rig.menu(.delegateTo(seat.id))
        case (.delegateToAgent, .button):
            // The page's Delegate button opens the picker; the picker's button for the agent writes.
            try await rig.press(ChatCopy.delegateName.filled(["agent": ChatCopy.anyAgent.text]))
            let picker = try await rig.sheet(titled: ChatCopy.delegateTo.text)
            try await rig.press(ChatCopy.delegateName.filled(["agent": seat.name]), in: picker)
        case (.setLabels, .menu): try await rig.menu(.taskAction(.setLabels))
        case (.setLabels, .button): try await rig.press(WorkspaceLabelCopy.setLabels.text)
        case (_, .menu): try await rig.menu(.taskAction(try #require(action)))
        case (_, .button): try await rig.press(try #require(action).title)
        }

        switch write {
        case .setLabels:
            let sheet = try await rig.sheet(titled: WorkspaceLabelCopy.setLabels.text)
            #expect(rig.writes.isEmpty, "choosing Set labels writes nothing")
            try await rig.press(WorkspaceLabelCopy.saveLabels.text, in: sheet)
        case .addTag, .changeTagKind, .removeTag, .resolveTag:
            let sheet = try await rig.sheet(titled: try #require(action).title)
            #expect(rig.writes.isEmpty, "choosing the command writes nothing")
            if write == .addTag {
                sheet.layoutSubtreeIfNeeded()
                let field = try #require(Self.textFields(in: sheet).first { $0.isEditable }, "the statement field")
                #expect(sheet.window?.makeFirstResponder(field) == true)
                let editor = try #require(field.currentEditor() as? NSTextView)
                editor.insertText("Waiting on keys", replacementRange: NSRange(location: NSNotFound, length: 0))
                try await rig.press(TaskTagCopy.add, in: sheet)
            } else {
                let shown = await ShellFixtures.eventually(timeout: .seconds(5)) {
                    sheet.layoutSubtreeIfNeeded()
                    return AXProbe.all(in: sheet).contains { AXProbe.label($0)?.contains("Sample statement") == true }
                }
                #expect(shown)
                let control = try #require(AXProbe.all(in: sheet).first {
                    AXProbe.role($0) == NSAccessibility.Role.button.rawValue
                        && AXProbe.label($0)?.contains("Sample statement") == true
                })
                #expect(AXProbe.press(control))
            }
        default: break
        }
        return Sent(try await rig.awaitWrite())
    }

    @Test("the menu entry and the page's button send the same operation, path, body and binding", arguments: Write.allCases)
    func menuMatchesButton(_ write: Write) async throws {
        let button = try await sent(write, via: .button)
        let menu = try await sent(write, via: .menu)
        #expect(menu == button)
        #expect(menu.hasKey && button.hasKey)
        #expect(menu.path["id"] == Self.taskID.contractString)
        switch write {
        case .changeTagKind, .removeTag, .resolveTag:
            #expect(menu.path["tid"] == Self.tagID.contractString)
            #expect(menu.body?["revision"] == .number(7), "the revision shown on the page")
        case .delegateToAgent: #expect(menu.body?["delegate_seat_id"] == .string(Self.seat.id.contractString))
        case .addTag: #expect(menu.body?["statement"] == .string("Waiting on keys"))
        default: break
        }
    }

    // MARK: choices that write nothing until confirmed

    // MARK: navigation

    /// Every place the navigator can have moved the owner to.
    struct Place: Equatable {
        var place: Navigator.Place
        var savedView: UUID?
        var openTask: UUID?
        var openInbox: UUID?
        var seat: UUID?
        var addTask: Bool
        var project: UUID?
        var labels: [UUID]
        @MainActor init(_ navigator: Navigator) {
            place = navigator.place
            savedView = navigator.savedViewID
            openTask = navigator.openTaskID
            openInbox = navigator.openInboxID
            seat = navigator.selectedSeatID
            addTask = navigator.isAddTaskPresented
            project = navigator.boardFilter.projectID
            labels = navigator.boardFilter.options.labelIDs
        }
    }

    private nonisolated static let viewID = UUID(uuidString: "a7a7a7a7-7777-4777-8777-a7a7a7a7a7a7")!
    private nonisolated static let projectID = UUID(uuidString: "a8a8a8a8-8888-4888-8888-a8a8a8a8a8a8")!

    /// The side pane and the toolbar mounted over a fresh context.
    @MainActor
    final class ChromeRig {
        let rig = ShellRig()
        let context: ScreenContext
        let window: ProbeWindow
        let host: NSHostingView<AnyView>

        init() async throws {
            let view = SavedView(
                id: CommandMenuActionParityTests.viewID, name: "Blocked work", position: 0, filters: ViewFilters(),
                layout: .list, grouping: .none, sorting: .priority)
            let project = Project(
                id: CommandMenuActionParityTests.projectID, name: "Sample project", imaginarium: false, goal: "Goal",
                budget: nil, spent: 0, paused: false, briefVersion: 1, brief: [], pausedBy: nil, openTasks: 0,
                contentDeletedAt: nil)
            rig.owner.script {
                $0.views = { ViewsList(views: [ViewWithCount(view: view, count: 1)]) }
                $0.listProjects = { ProjectsList(projects: [project]) }
                $0.searchWorkspace = { _ in
                    WorkspaceSearch(results: [
                        .init(kind: .view, id: CommandMenuActionParityTests.viewID.contractString, name: "Blocked work"),
                        .init(kind: .project, id: CommandMenuActionParityTests.projectID.contractString, name: "Sample project"),
                    ])
                }
            }
            context = ScreenContext(
                owner: rig.owner, feed: EventFeed(owner: rig.owner),
                health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
            let context = context
            (window, host) = ProbeWindow.host(
                AnyView(HStack(alignment: .top) {
                    SidePane(context: context, settingsAreOpen: false, signOut: {})
                    Toolbar(context: context)
                }),
                width: 900, height: 900)
            let drawn = await ShellFixtures.eventually(timeout: .seconds(5)) { [self] in
                host.layoutSubtreeIfNeeded()
                return AXProbe.contains("Blocked work", in: host) && AXProbe.contains("Sample project", in: host)
            }
            try #require(drawn, "the side pane lists the saved view and the project")
        }

        func close() {
            window.contentView = nil
            window.close()
            context.feed.stop()
        }

        func press(_ label: String) async throws {
            var found: NSObject?
            let drawn = await ShellFixtures.eventually(timeout: .seconds(5)) { [self] in
                host.layoutSubtreeIfNeeded()
                // A row's label may carry its count or badge after the name.
                found = AXProbe.control(label, in: host) ?? AXProbe.all(in: host).first {
                    AXProbe.role($0) == NSAccessibility.Role.button.rawValue
                        && (AXProbe.label($0)?.hasPrefix(label) == true || AXProbe.title($0)?.hasPrefix(label) == true)
                }
                return found != nil
            }
            try #require(drawn, "the button \"\(label)\" is mounted: \(AXProbe.texts(in: host))")
            #expect(AXProbe.press(try #require(found)))
        }

        func menu(_ destination: CommandMenuEntry.Destination, search: String? = nil) async throws {
            let menu = CommandMenuModel(context: context)
            if let search {
                menu.query = search
                await menu.search()
            }
            let entry = try #require(menu.entries.first { $0.destination == destination }, "\(destination)")
            await menu.perform(entry)
        }
    }

    enum Go: Sendable, CustomTestStringConvertible {
        case tab(Navigator.Place)
        case managedProjects
        case addTask
        case savedView
        case project
        var testDescription: String {
            switch self {
            case .tab(let place): "tab \(place)"
            case .managedProjects: "projects"
            case .addTask: "add task"
            case .savedView: "saved view"
            case .project: "project"
            }
        }
    }

    nonisolated static let goCases: [Go] = [
        Navigator.Place.board, .needsYou, .chat, .decided, .activity, .agents, .credentials, .handoff, .imaginarium, .rules,
    ].map { Go.tab($0) } + [.managedProjects, .addTask, .savedView, .project]

    private func landed(_ go: Go, via route: Route) async throws -> (start: Place, end: Place) {
        let rig = try await ChromeRig()
        defer { rig.close() }
        // Start somewhere the entry is not already: a tab other than the target.
        if case .tab(.credentials) = go { rig.context.navigator.show(.rules) } else { rig.context.navigator.show(.credentials) }
        let start = Place(rig.context.navigator)
        switch (go, route) {
        case (.tab(let place), .menu): try await rig.menu(.screen(place))
        case (.tab(let place), .button):
            let copy = try #require(SidePane.tabs.first { $0.place == place }).copy
            try await rig.press(copy.text)
        case (.managedProjects, .menu): try await rig.menu(.screen(.projects))
        case (.managedProjects, .button): try await rig.press(ShellCopy.manageProjectsAccessibility.text)
        case (.addTask, .menu): try await rig.menu(.addTask)
        case (.addTask, .button): try await rig.press(ShellCopy.addTask.text)
        case (.savedView, .menu): try await rig.menu(.view(Self.viewID), search: "Blocked")
        case (.savedView, .button): try await rig.press("Blocked work")
        case (.project, .menu): try await rig.menu(.project(Self.projectID), search: "Sample")
        case (.project, .button): try await rig.press("Sample project")
        }
        return (start, Place(rig.context.navigator))
    }

    @Test("the menu entry and the button take the owner to the same place", arguments: goCases)
    func navigationMatches(_ go: Go) async throws {
        let button = try await landed(go, via: .button)
        let menu = try await landed(go, via: .menu)
        #expect(menu.end == button.end)
        #expect(menu.end != menu.start, "the choice moved the owner")
        switch go {
        case .tab(let place): #expect(menu.end.place == place)
        case .managedProjects: #expect(menu.end.place == .projects)
        case .addTask: #expect(menu.end.addTask)
        case .savedView: #expect(menu.end.savedView == Self.viewID)
        case .project: #expect(menu.end.project == Self.projectID)
        }
    }
}
