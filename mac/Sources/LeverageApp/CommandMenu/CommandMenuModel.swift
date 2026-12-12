import Foundation
import LeverageKit
import Observation

enum KeyboardSelection {
    static func moving<ID: Equatable>(from id: ID?, by offset: Int, among ids: [ID]) -> ID? {
        guard let first = ids.first, let last = ids.last else { return nil }
        guard let id, let index = ids.firstIndex(of: id) else { return offset > 0 ? first : last }
        return ids[min(max(index + offset, 0), ids.count - 1)]
    }
}

struct CommandMenuEntry: Identifiable {
    enum Group: Hashable {
        case needsYou, screen, action, task, project, view, label, agent

        var title: String {
            switch self {
            case .needsYou: ShellCopy.tabNeedsYou.text
            case .screen: CommandMenuCopy.screens.text
            case .action: CommandMenuCopy.actions.text
            case .task: CommandMenuCopy.tasks.text
            case .project: CommandMenuCopy.projects.text
            case .view: CommandMenuCopy.views.text
            case .label: CommandMenuCopy.labels.text
            case .agent: CommandMenuCopy.agents.text
            }
        }
    }

    enum Destination: Hashable {
        case inbox(UUID)
        case screen(Navigator.Place)
        case task(UUID)
        case project(UUID)
        case view(UUID)
        case label(UUID)
        case agent(UUID)
        case addTask
        case openSelectedTask
        case taskAction(TaskPageCommand)
        case delegateTo(UUID)
        case taskInbox(UUID)
        case solution(item: UUID, number: Int)
    }

    let destination: Destination
    let group: Group
    let title: String
    var subtitle: String? = nil
    var id: Destination { destination }
}

/// The task the menu was opened on is held for the menu's lifetime. Each
/// command goes to that page model, which also owns its button's retry key.
@MainActor
@Observable
final class CommandMenuModel {
    private enum InboxTarget {
        case waitingForTask
        case bound(UUID?)
    }

    private let context: ScreenContext
    private let focusedInbox: NeedsYouRow?
    private let task: TaskPageModel?
    private let taskWasOpen: Bool
    private let taskTitle: String?
    @ObservationIgnored private var inboxTarget = InboxTarget.waitingForTask
    private(set) var selection: CommandMenuEntry.Destination?
    private var remote: WorkspaceSearch?
    private var answeredQuery: String?
    private(set) var searchFailure: ShellCopy?
    var query = "" {
        didSet {
            guard searchTerm != oldValue.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            selection = nil
            remote = nil
            answeredQuery = nil
            searchFailure = nil
        }
    }

    init(context: ScreenContext) {
        self.context = context
        if context.navigator.place == .needsYou, let selected = context.navigator.selectedInboxID {
            focusedInbox = context.needsYou.rows.first { $0.id == selected }
        } else {
            focusedInbox = nil
        }
        if let id = context.focusedTaskID {
            let page = context.taskPageModel(for: id)
            self.task = page
            self.taskWasOpen = context.navigator.openTaskID == id
            if page.page != nil { inboxTarget = .bound(page.openInboxItemID) }
            self.taskTitle = context.board.cards.first { $0.id == id }?.title
        } else {
            self.task = nil
            self.taskWasOpen = false
            self.taskTitle = nil
        }
    }

    var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isSearching: Bool { !searchTerm.isEmpty && answeredQuery != searchTerm }

    var entries: [CommandMenuEntry] {
        if searchTerm.isEmpty { return inboxEntries + screenEntries + actionEntries }
        let local = (screenEntries + actionEntries).filter { $0.title.localizedStandardContains(searchTerm) }
        let matches = local + (remote?.results.compactMap(workspaceEntry) ?? [])
        let byGroup = Dictionary(grouping: matches, by: \.group)
        var seen = Set<CommandMenuEntry.Group>()
        let groups = matches.map(\.group).filter { seen.insert($0).inserted }
        var remaining = 20
        return groups.enumerated().flatMap { index, group in
            let reserved = groups.count - index - 1
            let rows = byGroup[group, default: []].prefix(remaining - reserved)
            remaining -= rows.count
            return rows
        }
    }

    var selectedEntry: CommandMenuEntry? {
        let entries = self.entries
        return entries.first { $0.id == selection } ?? entries.first
    }

    func moveSelection(by offset: Int) {
        selection = KeyboardSelection.moving(from: selectedEntry?.id, by: offset, among: entries.map(\.id))
    }

    func readTask() async {
        guard !taskWasOpen, let task else { return }
        if task.page == nil { await task.loadIfNeeded() }
        else { await task.load() }
    }

    /// The first loaded page supplies the target when the task was still
    /// loading at open. Observation of the page refreshes the menu when it arrives.
    private var taskInboxID: UUID? {
        if case .bound(let id) = inboxTarget { return id }
        guard let task, task.page != nil else { return nil }
        let id = task.openInboxItemID
        inboxTarget = .bound(id)
        return id
    }

    func search() async {
        let term = searchTerm
        guard !term.isEmpty else { return }
        do {
            let result = try await context.owner.searchWorkspace(query: term)
            guard !Task.isCancelled, searchTerm == term else { return }
            remote = result
            answeredQuery = term
        } catch {
            guard !Task.isCancelled, searchTerm == term else { return }
            searchFailure = ShellCopy.sentence(for: error)
            answeredQuery = term
        }
    }

    private var inboxEntries: [CommandMenuEntry] {
        let names = context.inbox.openItemNames
        var items = context.inbox.openItems.filter { NeedsYouWords.isShown($0.kind) }
            .sorted { $0.openedSeq < $1.openedSeq }
            .map { item in
                let title = NeedsYouWords.heading(for: item, names: names)
                let subtitle = NeedsYouWords.taskID(of: item).map { names.taskTitle($0) }
                return (openedAt: item.openedAt, entry: CommandMenuEntry(
                    destination: .inbox(item.id), group: .needsYou, title: title,
                    subtitle: subtitle == title ? nil : subtitle))
            }
        if let local = context.subscription.needsYouRow, let due = context.subscription.paymentDue {
            items.append((due.declinedOn, CommandMenuEntry(destination: .inbox(local.id), group: .needsYou,
                                                          title: local.heading)))
        }
        return items.sorted { $0.openedAt < $1.openedAt }.map(\.entry)
    }

    private var screenEntries: [CommandMenuEntry] {
        SidePane.tabs.map { CommandMenuEntry(destination: .screen($0.place), group: .screen, title: $0.copy.text) } + [
            CommandMenuEntry(destination: .screen(.projects), group: .screen, title: ShellCopy.projects.text),
            CommandMenuEntry(destination: .screen(.subscription), group: .screen, title: ShellCopy.subscription.text),
        ]
    }

    private var actionEntries: [CommandMenuEntry] {
        var actions = [CommandMenuEntry(destination: .addTask, group: .action, title: ShellCopy.addTask.text)]
        if let row = focusedInbox {
            actions += row.solutions.enumerated().map { index, solution in
                let number = index + 1
                return CommandMenuEntry(destination: .solution(item: row.id, number: number), group: .action,
                                        title: NeedsYouCopy.numbered(number, text: solution.text), subtitle: row.heading)
            }
        }
        guard let task else { return actions }
        let subtitle = task.title.isEmpty ? taskTitle : task.title
        actions.append(CommandMenuEntry(destination: .openSelectedTask, group: .action,
                                        title: CommandMenuCopy.openTask.text, subtitle: subtitle))
        if task.allows(.delegate) {
            actions += task.delegateChoices.map {
                CommandMenuEntry(destination: .delegateTo($0.id), group: .action,
                                 title: ChatCopy.delegateName.filled(["agent": $0.name]), subtitle: subtitle)
            }
        }
        actions += TaskPageCommand.allCases.filter { $0 != .delegate && task.allows($0) }.map {
            CommandMenuEntry(destination: .taskAction($0), group: .action, title: $0.title, subtitle: subtitle)
        }
        if let id = taskInboxID, task.hasOpenInboxItem(id) {
            actions.append(CommandMenuEntry(destination: .taskInbox(id), group: .action,
                                            title: CommandMenuCopy.openInNeedsYou.text, subtitle: subtitle))
        }
        return actions
    }

    private func workspaceEntry(_ hit: WorkspaceSearch.Result) -> CommandMenuEntry? {
        guard let id = UUID(uuidString: hit.id) else { return nil }
        switch hit.kind {
        case .task: return CommandMenuEntry(destination: .task(id), group: .task, title: hit.name)
        case .project: return CommandMenuEntry(destination: .project(id), group: .project, title: hit.name)
        case .view: return CommandMenuEntry(destination: .view(id), group: .view, title: hit.name)
        case .label: return CommandMenuEntry(destination: .label(id), group: .label, title: hit.name)
        case .agent: return CommandMenuEntry(destination: .agent(id), group: .agent, title: hit.name)
        case .screen, .action: return nil
        }
    }

    func perform(_ entry: CommandMenuEntry, usingShortcuts: Bool = false) async {
        let navigator = context.navigator
        if entry.destination != .addTask { context.setup.skipAssistant() }
        switch entry.destination {
        case .inbox(let id):
            if usingShortcuts { navigator.shortcut(.needsYou) }
            navigator.open(inboxItem: id)
        case .screen(let place):
            if usingShortcuts && (place != .board || navigator.place != .board) { navigator.shortcut(place) }
            else if place == .board { navigator.selectBoard() }
            else { navigator.show(place) }
        case .task(let id): navigator.open(task: id)
        case .project(let id): navigator.showProjectAlone(id)
        case .view(let id): navigator.selectSavedView(id)
        case .label(let id): navigator.selectLabel(id)
        case .agent(let id): navigator.open(seat: id)
        case .addTask: navigator.presentAddTask()
        case .openSelectedTask:
            if let task { context.openTaskPage(task) }
        case .taskAction(let action):
            guard let task, task.allows(action) else { return }
            context.openTaskPage(task)
            await task.perform(action)
        case .delegateTo(let seat):
            guard let task, task.allows(.delegate), task.delegateChoices.contains(where: { $0.id == seat }) else { return }
            context.openTaskPage(task)
            await task.changeDelegate(to: seat)
        case .solution(let id, let number):
            guard let row = focusedInbox, row.id == id else { return }
            navigator.open(inboxItem: id)
            await context.needsYou.pick(number: number, on: row)
        case .taskInbox(let id):
            guard task?.hasOpenInboxItem(id) == true else { return }
            if usingShortcuts { navigator.shortcut(.needsYou) }
            navigator.open(inboxItem: id)
        }
    }
}
