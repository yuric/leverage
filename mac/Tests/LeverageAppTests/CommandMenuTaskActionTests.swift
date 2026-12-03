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
            $0.updateTag = { _, _, key in TaskScreenFixtures.plain(.removeTag, key: key) }
            $0.draftContract = { _, key in
                .completed(DraftContractResult(jobID: UUID()), key: key.value, command: .draftContract)
            }
        }
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        return (rig, context)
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

    @Test("the tag actions open the sheet of their command, and the sheet's Blocked, Warning and remove writes reach the API")
    func tagSheetWrites() async throws {
        let page = try backlogPage()
        let (rig, context) = makeRig(showing: page)
        context.navigator.open(task: taskID)
        let model = context.taskPageModel(for: taskID)
        await model.load()
        let menu = CommandMenuModel(context: context)
        let titles = [TaskPageCommand.addTag, .changeTag, .removeTag, .resolveTag].map { action in
            menu.entries.first { $0.destination == .taskAction(action) }?.title
        }
        #expect(titles == ["Add tag", "Change tag kind", "Remove tag", "Resolve tag"])

        // The sheet's buttons call updateTag; a Blocked tag is changed to Warning, a Warning to Blocked.
        await model.updateTag(.change(blockedTagID, revision: 3, kind: .warning))
        await model.updateTag(.change(warningTagID, revision: 4, kind: .blocked))
        await model.updateTag(.remove(warningTagID, revision: 4))
        await model.updateTag(.resolve(blockedTagID, revision: 3))
        #expect(writes(rig) == [.changeTag, .changeTag, .removeTag, .resolveTaskTag])
        #expect(rig.owner.calls.filter { $0.operation == .changeTag }.map { $0.body?["kind"] }
                == [.string("warning"), .string("blocked")])
    }

    @Test("a command the page does not allow has no menu row: no Continue without the owner's pause, no clear without a delegate")
    func disallowedCommandsAreAbsent() async throws {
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
