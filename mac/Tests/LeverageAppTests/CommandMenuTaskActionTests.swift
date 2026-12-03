import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

/// "Every menu action runs the same command as its button" (Directing,
/// Command menu). Each case of `TaskPageCommand` is chosen from the menu
/// and must leave the state, or send the write, that its button leaves.
@MainActor
@Suite("Command menu task actions")
struct CommandMenuTaskActionTests {
    private let taskID = UUID(uuidString: "44444444-4444-4444-8444-44444444aaaa")!
    private let seat = NamedSeat(id: UUID(uuidString: "55555555-5555-4555-8555-55555555aaaa")!, name: "Claude")
    private let blockedTagID = UUID(uuidString: "66666666-6666-4666-8666-66666666aaaa")!
    private let warningTagID = UUID(uuidString: "77777777-7777-4777-8777-77777777aaaa")!
    /// Every context a test makes, so that each test stops the event feeds it started.
    private let contexts = Contexts()

    @MainActor
    private final class Contexts {
        var made: [ScreenContext] = []

        func stopFeeds() {
            made.forEach { $0.feed.stop() }
            made = []
        }
    }

    private func tag(_ id: UUID, kind: String, revision: Int) throws -> OwnerTaskTag {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(OwnerTaskTag.self, from: Data("""
            {"tag":{"id":"\(id)","task_id":"\(taskID)","kind":"\(kind)","state":"open","revision":\(revision),
            "statement":"Sample statement","added_by_kind":"owner","added_at":"2026-12-01T00:00:00Z"},
            "related_task":null,"source_task":{"title":"Example task","state":"backlog"}}
            """.utf8))
    }

    /// A Backlog task that allows every command except Continue.
    private func backlogPage() throws -> TaskPage {
        let summary = TaskScreenFixtures.summary(.backlog, id: taskID, title: "Example task")
        var page = TaskPage(
            task: summary, reviewerSeatExists: true, asOfSeq: 5,
            delegation: TaskDelegation(seat: seat, canClear: true, choices: [seat]))
        page.tags = [try tag(blockedTagID, kind: "blocked", revision: 3), try tag(warningTagID, kind: "warning", revision: 4)]
        return page
    }

    /// A working task whose pause is the owner's own: it allows Continue.
    private func pausedPage() -> TaskPage {
        TaskScreenFixtures.page(
            TaskScreenFixtures.summary(.working, id: taskID, title: "Example task"),
            holds: [TaskScreenFixtures.hold(.ownerHold, taskID: taskID)])
    }

    private func makeRig(showing page: TaskPage) -> (ShellRig, ScreenContext) {
        let rig = ShellRig()
        rig.owner.script {
            $0.task = { _ in page }
            $0.holdTask = { _, key in TaskScreenFixtures.plain(.hold, key: key) }
            $0.resumeTask = { _, key in TaskScreenFixtures.plain(.resume, key: key) }
            $0.setDelegate = { _, _, key in TaskScreenFixtures.plain(.setDelegate, key: key) }
            $0.clearDelegate = { _, key in TaskScreenFixtures.plain(.clearDelegate, key: key) }
            $0.updateTag = { _, action, key in TaskScreenFixtures.plain(Self.command(for: action), key: key) }
            $0.draftContract = { _, key in
                .completed(DraftContractResult(jobID: UUID()), key: key.value, command: .draftContract)
            }
        }
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        contexts.made.append(context)
        return (rig, context)
    }

    /// The command the server records for each tag action (registry.json, each operation's `commands`).
    private nonisolated static func command(for action: OwnerTagAction) -> CommandName {
        switch action {
        case .add: .addTag
        case .change: .changeTag
        case .resolve: .resolveTag
        case .remove: .removeTag
        case .offerAgain: .offerBlockedTaskAgain
        }
    }

    private func writes(_ rig: ShellRig) -> [ContractOperation] {
        rig.owner.calls.filter { $0.operation.method == .post }.map(\.operation)
    }

    /// Opens the page, picks `destination` in a fresh menu and returns what the pick left.
    private func choose(
        _ destination: CommandMenuEntry.Destination, page: TaskPage
    ) async throws -> (ShellRig, TaskPageModel) {
        let (rig, context) = makeRig(showing: page)
        context.navigator.open(task: taskID)
        let model = context.taskPageModel(for: taskID)
        await model.load()
        let menu = CommandMenuModel(context: context)
        let entry = try #require(menu.entries.first { $0.destination == destination }, "\(destination)")
        await menu.perform(entry)
        #expect(context.navigator.openTaskID == taskID)
        return (rig, model)
    }

    @Test("every task command is offered by the menu and leaves what its button leaves")
    func everyCommand() async throws {
        defer { contexts.stopFeeds() }
        for action in TaskPageCommand.allCases {
            // An exhaustive switch: a new case does not compile until it is covered here.
            switch action {
            case .addTag, .changeTag, .removeTag, .resolveTag:
                let (rig, model) = try await choose(.taskAction(action), page: backlogPage())
                #expect(model.tagCommand == action, "\(action)")
                #expect(writes(rig).isEmpty, "\(action) opens its sheet and writes nothing")
            case .delegate:
                // The menu lists each allowed agent by name instead of one Delegate row.
                let (rig, model) = try await choose(.delegateTo(seat.id), page: backlogPage())
                #expect(model.delegateChoices == [seat])
                let write = try #require(rig.owner.calls.first { $0.operation == .setDelegate })
                #expect(write.body?["delegate_seat_id"] == .string(seat.id.contractString))
                let (_, context) = makeRig(showing: try backlogPage())
                context.navigator.open(task: taskID)
                await context.taskPageModel(for: taskID).load()
                #expect(!CommandMenuModel(context: context).entries.contains { $0.destination == .taskAction(.delegate) })
            case .clearDelegate:
                let (rig, _) = try await choose(.taskAction(action), page: backlogPage())
                #expect(writes(rig) == [.clearDelegate])
                #expect(rig.owner.calls.last { $0.operation == .clearDelegate }?.path == ["id": taskID.contractString])
            case .setLabels:
                let (rig, model) = try await choose(.taskAction(action), page: backlogPage())
                #expect(model.showsLabelPicker)
                #expect(writes(rig).isEmpty)
            case .changePriority, .moveToProject:
                let (rig, model) = try await choose(.taskAction(action), page: backlogPage())
                #expect(model.settings != nil, "\(action) opens Task settings, as the page's button does")
                #expect(writes(rig).isEmpty)
            case .hold:
                let (rig, _) = try await choose(.taskAction(action), page: backlogPage())
                #expect(writes(rig) == [.holdTask])
                #expect(rig.owner.calls.first { $0.operation == .holdTask }?.path == ["id": taskID.contractString])
            case .resume:
                let (rig, _) = try await choose(.taskAction(action), page: pausedPage())
                #expect(writes(rig) == [.resumeTask])
                #expect(rig.owner.calls.first { $0.operation == .resumeTask }?.path == ["id": taskID.contractString])
            case .draftContract:
                let (rig, _) = try await choose(.taskAction(action), page: backlogPage())
                #expect(writes(rig) == [.draftContract])
                #expect(rig.owner.calls.first { $0.operation == .draftContract }?.path == ["id": taskID.contractString])
            case .cancel:
                let (rig, model) = try await choose(.taskAction(action), page: backlogPage())
                #expect(model.isConfirmingCancel)
                #expect(writes(rig).isEmpty, "Cancel waits for the owner's confirmation")
            }
        }
    }

    /// One tag action from the menu to the API, through the mounted task page: a fresh page holding one
    /// tag, the menu row, the sheet the page presents for it, and that sheet's own control. The fake answers
    /// as the server does (tag_entry.rb): only the displayed task, tag and revision are accepted.
    private func tagWrite(
        _ command: TaskPageCommand, tagKind: String, revision: Int,
        act: @MainActor (_ sheet: NSWindow) async throws -> Void = { try Self.pressDisplayedTag(in: $0) }
    ) async throws -> (call: FakeCall?, model: TaskPageModel, sheetTitle: Bool) {
        let summary = TaskScreenFixtures.summary(.backlog, id: taskID, title: "Example task")
        var page = TaskPage(task: summary, reviewerSeatExists: true, asOfSeq: 5)
        page.tags = [try tag(blockedTagID, kind: tagKind, revision: revision)]
        let (rig, context) = makeRig(showing: page)
        let taskID = taskID, tagID = blockedTagID
        rig.owner.script {
            $0.updateTag = { task, action, key in
                if case .add = action {
                    guard task == taskID else {
                        return .refused(
                            Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value, command: .addTag)
                    }
                    return TaskScreenFixtures.plain(.addTag, key: key)
                }
                let current: (UUID, Int)? = switch action {
                case .change(let id, let rev, _), .resolve(let id, let rev), .remove(let id, let rev): (id, rev)
                default: nil
                }
                guard task == taskID, current?.0 == tagID, current?.1 == revision else {
                    return .refused(
                        Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value,
                        command: Self.command(for: action))
                }
                return TaskScreenFixtures.plain(Self.command(for: action), key: key)
            }
        }

        // The page is open and drawn before the owner opens the menu.
        context.navigator.open(task: taskID)
        let (window, host) = ProbeWindow.host(TaskPageView().environment(context), width: 900, height: 700)
        defer {
            window.sheets.forEach { window.endSheet($0) }
            window.contentView = nil
            window.close()
        }
        let model = context.taskPageModel(for: taskID)
        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) {
            host.layoutSubtreeIfNeeded()
            return model.page != nil && AXProbe.contains("Example task", in: host)
        }, "the task page is drawn")

        let menu = CommandMenuModel(context: context)
        let entry = try #require(menu.entries.first { $0.destination == .taskAction(command) })
        await menu.perform(entry)
        #expect(writes(rig).isEmpty, "choosing the command writes nothing")

        // The sheet the page itself presents, headed by the chosen command.
        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) {
            host.layoutSubtreeIfNeeded()
            return window.attachedSheet?.contentView.map { AXProbe.texts(in: $0).contains(command.title) } == true
        }, "the page presents its \(command.title) sheet")
        let sheet = try #require(window.attachedSheet)
        let titled = sheet.contentView.map { AXProbe.texts(in: $0).contains(command.title) } == true
        try await act(sheet)
        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) { !writes(rig).isEmpty }, "the sheet's control writes")
        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) { model.tagCommand == nil && !model.isBusy },
                "the sheet closes once the write worked")
        return (rig.owner.calls.first { $0.operation.method == .post }, model, titled)
    }

    /// Presses the sheet's control for the one displayed tag.
    private static func pressDisplayedTag(in sheet: NSWindow) throws {
        let content = try #require(sheet.contentView)
        content.layoutSubtreeIfNeeded()
        let control = try #require(AXProbe.all(in: content).first {
            AXProbe.role($0) == NSAccessibility.Role.button.rawValue && AXProbe.label($0)?.contains("Sample statement") == true
        }, "the sheet's control for the displayed tag: \(AXProbe.texts(in: content))")
        #expect(AXProbe.press(control))
    }

    private static func textFields(in view: NSView) -> [NSTextField] {
        ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap { textFields(in: $0) }
    }

    @Test("Add tag from the menu writes the statement typed in the sheet the page presents, as a Warning")
    func addTag() async throws {
        defer { contexts.stopFeeds() }
        let statement = "Waiting on the signing keys"
        let result = try await tagWrite(.addTag, tagKind: "blocked", revision: 2) { sheet in
            let content = try #require(sheet.contentView)
            content.layoutSubtreeIfNeeded()
            // The statement field: typed into through the window's field editor, as the keyboard does.
            let field = try #require(Self.textFields(in: content).first { $0.isEditable }, "the sheet's statement field")
            #expect(sheet.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText(statement, replacementRange: NSRange(location: NSNotFound, length: 0))
            let add = try #require(await Self.enabledAdd(in: content), "Add is enabled once a statement is typed")
            #expect(AXProbe.press(add))
        }
        let call = try #require(result.call)
        #expect(call.operation == .addTag)
        #expect(call.path == ["id": taskID.contractString])
        #expect(call.body == .object(["kind": .string("warning"), "statement": .string(statement)]))
        #expect(result.sheetTitle, "the sheet is the Add tag sheet")
    }

    private static func enabledAdd(in content: NSView) async -> NSObject? {
        var found: NSObject?
        _ = await ShellFixtures.eventually(timeout: .seconds(5)) {
            content.layoutSubtreeIfNeeded()
            found = AXProbe.control(TaskTagCopy.add, in: content).flatMap { AXProbe.isEnabled($0) ? $0 : nil }
            return found != nil
        }
        return found
    }

    @Test("Change tag kind from the menu turns a displayed Blocked tag into Warning, and a Warning into Blocked, on its shown revision")
    func changeTagKind() async throws {
        defer { contexts.stopFeeds() }
        for (current, requested) in [("blocked", "warning"), ("warning", "blocked")] {
            let result = try await tagWrite(.changeTag, tagKind: current, revision: 7)
            let call = try #require(result.call, "\(current)")
            #expect(call.operation == .changeTag)
            #expect(call.path == ["id": taskID.contractString, "tid": blockedTagID.contractString])
            #expect(call.body?["revision"] == .number(7))
            #expect(call.body?["kind"] == .string(requested), "\(current) becomes \(requested)")
            #expect(result.sheetTitle, "the sheet is the Change tag kind sheet")
        }
    }

    @Test("Remove tag and Resolve tag from the menu write on the displayed tag and revision")
    func removeAndResolveTag() async throws {
        defer { contexts.stopFeeds() }
        let remove = try await tagWrite(.removeTag, tagKind: "warning", revision: 4)
        let removed = try #require(remove.call)
        #expect(removed.operation == .removeTag)
        #expect(removed.path == ["id": taskID.contractString, "tid": blockedTagID.contractString])
        #expect(removed.body?["revision"] == .number(4))
        #expect(remove.sheetTitle, "the sheet is the Remove tag sheet")

        let resolve = try await tagWrite(.resolveTag, tagKind: "blocked", revision: 9)
        let resolved = try #require(resolve.call)
        #expect(resolved.operation == .resolveTaskTag)
        #expect(resolved.path == ["id": taskID.contractString, "tid": blockedTagID.contractString])
        #expect(resolved.body?["revision"] == .number(9))
        #expect(resolve.sheetTitle, "the sheet is the Resolve tag sheet")
    }

    @Test("the menu names the four tag commands")
    func tagCommandTitles() async throws {
        defer { contexts.stopFeeds() }
        let (_, context) = makeRig(showing: try backlogPage())
        context.navigator.open(task: taskID)
        await context.taskPageModel(for: taskID).load()
        let menu = CommandMenuModel(context: context)
        let titles = [TaskPageCommand.addTag, .changeTag, .removeTag, .resolveTag].map { action in
            menu.entries.first { $0.destination == .taskAction(action) }?.title
        }
        #expect(titles == ["Add tag", "Change tag kind", "Remove tag", "Resolve tag"])
    }

    @Test("a command the page does not allow has no menu row: no Continue without the owner's pause, no clear without a delegate")
    func disallowedCommandsAreAbsent() async throws {
        defer { contexts.stopFeeds() }
        let plain = TaskScreenFixtures.page(TaskScreenFixtures.summary(.working, id: taskID, title: "Example task"))
        let (_, context) = makeRig(showing: plain)
        context.navigator.open(task: taskID)
        await context.taskPageModel(for: taskID).load()
        let menu = CommandMenuModel(context: context)
        for action in [TaskPageCommand.resume, .clearDelegate, .draftContract, .removeTag, .resolveTag, .changeTag] {
            #expect(!menu.entries.contains { $0.destination == .taskAction(action) }, "\(action)")
        }
        #expect(menu.entries.contains { $0.destination == .taskAction(.hold) })
    }
}
