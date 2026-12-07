import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

/// The command-menu items that `CommandMenuActionParityTests` and `CommandMenuTaskActionTests` do not hold
/// (V47): every action FR-147 lists is offered on a focused task, Cancel behaves as its button does, the
/// Subscription entry takes the owner where the account menu's item does, and Open task and Open in Needs you
/// land on the page and item the task page itself uses.
@MainActor
@Suite("Command menu parity gaps")
struct CommandMenuParityGapTests {
    private nonisolated static let taskID = UUID(uuidString: "c4c4c4c4-4444-4444-8444-c4c4c4c4c4c4")!
    private nonisolated static let seat = NamedSeat(id: UUID(uuidString: "c5c5c5c5-5555-4555-8555-c5c5c5c5c5c5")!, name: "Claude")

    private func tag(_ id: UUID, kind: String) throws -> OwnerTaskTag {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(OwnerTaskTag.self, from: Data("""
            {"tag":{"id":"\(id)","task_id":"\(Self.taskID)","kind":"\(kind)","state":"open","revision":2,
            "statement":"Sample statement","added_by_kind":"owner","added_at":"2026-12-01T00:00:00Z"},
            "related_task":null,"source_task":{"title":"Example task","state":"backlog"}}
            """.utf8))
    }

    /// A Backlog task with a delegate, a Blocked and a Warning tag and two open Needs you items, the older first
    /// in `item`, a newer one in `newer`, listed newest first so that only the oldest-first rule picks `item`.
    private func fullPage() throws -> (TaskPage, InboxItem) {
        let item = NeedsYouFixtures.item(.pastRoundLimit, seq: 4, task: Self.taskID)
        let newer = NeedsYouFixtures.item(.taskBudgetReached, seq: 9, task: Self.taskID)
        var page = TaskPage(
            task: TaskScreenFixtures.summary(.backlog, id: Self.taskID, title: "Example task"),
            inboxItems: [newer, item], reviewerSeatExists: true, asOfSeq: 5,
            delegation: TaskDelegation(seat: Self.seat, canClear: true, choices: [Self.seat]))
        page.tags = [try tag(UUID(), kind: "blocked"), try tag(UUID(), kind: "warning")]
        return (page, item)
    }

    private func openContext(_ rig: ShellRig, page: TaskPage) async -> ScreenContext {
        rig.owner.script { $0.task = { _ in page } }
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        context.navigator.open(task: Self.taskID)
        await context.taskPageModel(for: Self.taskID).load()
        return context
    }

    // MARK: FR-147 lists every action, and each is offered on the focused task

    @Test("a focused task is offered every action FR-147 names, by the names its buttons carry")
    func everyListedActionIsOffered() async throws {
        let (page, item) = try fullPage()
        let rig = ShellRig()
        let context = await openContext(rig, page: page)
        defer { context.feed.stop() }
        let menu = CommandMenuModel(context: context)
        let titles = menu.entries.filter { $0.group == .action }.map(\.title)
        let expected = [
            // Open, Delegate to {agent}, Let any agent take it
            "Open task", "Delegate to Claude", "Let any agent take it",
            // Change priority, Move to project, Add tag, Remove tag, Resolve tag, Set labels
            "Change priority", "Move to project", "Add tag", "Remove tag", "Resolve tag", "Set labels",
            // Hold, Draft contract, Cancel, Open in Needs you (Resume is offered only while paused, below)
            "Pause this task", "Draft the details", "Cancel task", "Open in Needs you",
        ]
        for title in expected { #expect(titles.contains(title), "\(title) in \(titles)") }
        #expect(menu.entries.contains { $0.destination == .taskInbox(item.id) })
    }

    @Test("Resume is offered on a task the owner paused, in place of Hold")
    func resumeIsOffered() async throws {
        let page = TaskScreenFixtures.page(
            TaskScreenFixtures.summary(.working, id: Self.taskID, title: "Example task"),
            holds: [TaskScreenFixtures.hold(.ownerHold, taskID: Self.taskID)])
        let rig = ShellRig()
        let context = await openContext(rig, page: page)
        defer { context.feed.stop() }
        let titles = CommandMenuModel(context: context).entries.map(\.title)
        #expect(titles.contains("Continue this task"))
        #expect(!titles.contains("Pause this task"))
    }

    // MARK: Cancel

    /// Cancel on a task paused at the round limit, through the page's own Cancel button or the menu's entry,
    /// then the owner's confirmation. Returns the cancel calls that left and whether the choice alone wrote.
    private func cancelled(
        via route: CommandMenuActionParityTests.Route
    ) async throws -> (calls: [FakeCall], wroteBeforeConfirm: Bool) {
        let page = TaskScreenFixtures.page(
            TaskScreenFixtures.summary(.working, id: Self.taskID, title: "Example task"),
            holds: [TaskScreenFixtures.hold(.roundsExceeded, taskID: Self.taskID)])
        let rig = try await CommandMenuActionParityTests.TaskRig(page: page)
        defer { rig.close() }
        rig.rig.owner.script { $0.cancelTask = { _, key in TaskScreenFixtures.plain(.cancel, key: key) } }
        switch route {
        case .menu:
            let menu = CommandMenuModel(context: rig.context)
            let entry = try #require(menu.entries.first { $0.destination == .taskAction(.cancel) })
            await menu.perform(entry)
        case .button: try await rig.press(TaskPageCopy.cancelTask.text)
        }
        let asked = await ShellFixtures.eventually(timeout: .seconds(5)) { rig.model.isConfirmingCancel }
        #expect(asked, "Cancel asks the owner to confirm")
        let early = rig.rig.owner.calls.contains { $0.operation == .cancelTask }
        await rig.model.confirmCancel()
        #expect(rig.rig.owner.calls.filter { $0.operation == .cancelTask }.allSatisfy { $0.path == ["id": rig.model.taskID.contractString] })
        return (rig.rig.owner.calls.filter { $0.operation == .cancelTask }, early)
    }

    @Test("Cancel from the menu and the page's Cancel button each wait for confirmation, then send the same call")
    func cancelMatchesButton() async throws {
        let button = try await cancelled(via: .button)
        let menu = try await cancelled(via: .menu)
        #expect(!button.wroteBeforeConfirm && !menu.wroteBeforeConfirm)
        #expect(button.calls.count == 1 && menu.calls.count == 1)
        #expect(CommandMenuActionParityTests.Sent(menu.calls[0]) == CommandMenuActionParityTests.Sent(button.calls[0]))
        #expect(menu.calls[0].key != nil)
    }

    // MARK: Open task and Open in Needs you

    @Test("Open task and a search result for the task each open the page the owner's own open does")
    func openTaskLandsOnItsPage() async throws {
        let (page, _) = try fullPage()
        let rig = ShellRig()
        let context = await openContext(rig, page: page)
        defer { context.feed.stop() }
        context.navigator.show(.rules)
        context.navigator.open(task: Self.taskID)
        let expected = CommandMenuActionParityTests.Place(context.navigator)

        // The menu is opened on the task, then the owner is somewhere else when the entry is chosen.
        let menu = CommandMenuModel(context: context)
        context.navigator.show(.rules)
        await menu.perform(try #require(menu.entries.first { $0.destination == .openSelectedTask }))
        #expect(CommandMenuActionParityTests.Place(context.navigator) == expected)

        context.navigator.show(.rules)
        rig.owner.script {
            $0.searchWorkspace = { _ in
                WorkspaceSearch(results: [.init(kind: .task, id: Self.taskID.contractString, name: "Example task")])
            }
        }
        let searching = CommandMenuModel(context: context)
        searching.query = "Example"
        await searching.search()
        await searching.perform(try #require(searching.entries.first { $0.destination == .task(Self.taskID) }))
        #expect(CommandMenuActionParityTests.Place(context.navigator) == expected)
        #expect(expected.openTask == Self.taskID)
    }

    @Test("Open in Needs you opens the item the task page's own Open in Needs you opens")
    func openInNeedsYouBindsThePagesItem() async throws {
        let (page, item) = try fullPage()
        let rig = ShellRig()
        let context = await openContext(rig, page: page)
        defer { context.feed.stop() }
        let pages = try #require(context.taskPageModel(for: Self.taskID).openInboxItemID)
        #expect(pages == item.id, "the page's pull-down opens its oldest open item")
        let menu = CommandMenuModel(context: context)
        let entry = try #require(menu.entries.first { $0.destination == .taskInbox(pages) })
        await menu.perform(entry)
        #expect(context.navigator.place == .needsYou)
        #expect(context.navigator.openInboxID == pages)
    }

    // MARK: Subscription

    @Test("the Subscription entry and the account menu's Subscription item open the same place")
    func subscriptionMatchesAccountMenu() async throws {
        _ = NSApplication.shared
        func landed(viaCommandMenu: Bool) async throws -> CommandMenuActionParityTests.Place {
            let rig = ShellRig()
            let context = ScreenContext(
                owner: rig.owner, feed: EventFeed(owner: rig.owner),
                health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
            defer { context.feed.stop() }
            context.navigator.show(.credentials)
            if viaCommandMenu {
                let commands = CommandMenuModel(context: context)
                await commands.perform(try #require(commands.entries.first { $0.destination == .screen(.subscription) }))
            } else {
                let anchor = AccountMenuAnchor()
                let account = anchor.makeMenu(title: ShellFixtures.madeUpEmail, planLine: "No subscription")
                let index = try #require(account.items.firstIndex { $0.title == ShellCopy.subscription.text })
                account.performActionForItem(at: index)
                AccountMenu.perform(
                    anchor.choice, openSubscription: { [navigator = context.navigator] in AccountMenu.openSubscription(on: navigator) },
                    openSettings: {}, signOut: {})
            }
            return .init(context.navigator)
        }
        let button = try await landed(viaCommandMenu: false)
        let entry = try await landed(viaCommandMenu: true)
        #expect(entry == button)
        #expect(entry.place == .subscription)
    }
}
