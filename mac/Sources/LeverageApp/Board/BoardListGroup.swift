import Foundation
import LeverageKit

/// The list's groups preserve a distinct row identity when a task has two labels.
struct BoardListGroup: Identifiable {
    enum Key: Hashable {
        case all, state(TaskState), project(UUID?), agent(UUID?), label(UUID?), priority(Priority)
    }

    struct Row: Identifiable {
        struct ID: Hashable { let group: Key; let task: UUID }

        let id: ID
        let card: BoardCard
    }

    let id: Key
    let title: String
    let rows: [Row]

    static func make(
        cards: [BoardCard], grouping: ViewGrouping, sorting: ViewSorting, projects: [Project]
    ) -> [BoardListGroup] {
        let projectNames = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, ProjectsCopy.projectName($0)) })
        let sorted = cards.sorted { first, second in ordered(first, before: second, by: sorting) }
        let labels = Dictionary(sorted.flatMap(\.labels).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let agentNames: [(UUID, String)] = sorted.compactMap { card in
            guard let id = card.agentID, let name = card.agentName else { return nil }
            return (id, name)
        }
        let agents = Dictionary(agentNames, uniquingKeysWith: { first, _ in first })
        var buckets: [Key: [Row]] = [:]
        var seen = Set<Row.ID>()
        for card in sorted {
            for key in keys(for: card, grouping: grouping) {
                let id = Row.ID(group: key, task: card.id)
                if seen.insert(id).inserted { buckets[key, default: []].append(Row(id: id, card: card)) }
            }
        }
        return buckets.map { key, rows in
            let title: String
            switch key {
            case .all: title = ""
            case .state(let value): title = AnalyticsCopy.state(value).text
            case .project(let id): title = id.flatMap { projectNames[$0] } ?? BoardListCopy.noProject.text
            case .agent(let id): title = id.map { agents[$0] ?? BoardCopy.anAgent.text } ?? BoardListCopy.noAgent.text
            case .label(let id): title = id.flatMap { labels[$0] } ?? BoardListCopy.noLabel.text
            case .priority(let value): title = BoardListCopy.priority(value)
            }
            return BoardListGroup(id: key, title: title, rows: rows)
        }
        .sorted(by: groupsOrdered)
    }

    private static func ordered(_ first: BoardCard, before second: BoardCard, by sorting: ViewSorting) -> Bool {
        switch sorting {
        case .priority:
            if first.priority != second.priority { return first.priority.barCount > second.priority.barCount }
        case .timeInState:
            if first.stateChangedAt != second.stateChangedAt {
                return (first.stateChangedAt ?? .distantFuture) < (second.stateChangedAt ?? .distantFuture)
            }
        case .lastChange:
            if first.lastChangedAt != second.lastChangedAt {
                return (first.lastChangedAt ?? .distantPast) > (second.lastChangedAt ?? .distantPast)
            }
        case .spend:
            if first.spent != second.spent { return first.spent > second.spent }
        }
        let titleOrder = first.title.localizedStandardCompare(second.title)
        if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
        return first.id.contractString < second.id.contractString
    }

    private static func keys(for card: BoardCard, grouping: ViewGrouping) -> [Key] {
        switch grouping {
        case .none: [.all]
        case .state: [.state(card.state)]
        case .project: [.project(card.projectID)]
        case .agent: [.agent(card.agentID)]
        case .priority: [.priority(card.priority)]
        case .label: card.labels.isEmpty ? [.label(nil)] : card.labels.map { .label($0.id) }
        }
    }

    private static func groupsOrdered(_ first: BoardListGroup, _ second: BoardListGroup) -> Bool {
        switch (first.id, second.id) {
        case (.state(let lhs), .state(let rhs)):
            return TaskState.allCases.firstIndex(of: lhs)! < TaskState.allCases.firstIndex(of: rhs)!
        case (.priority(let lhs), .priority(let rhs)):
            return lhs.barCount > rhs.barCount
        case (.project(nil), _), (.agent(nil), _), (.label(nil), _):
            return false
        case (_, .project(nil)), (_, .agent(nil)), (_, .label(nil)):
            return true
        default:
            let names = first.title.localizedStandardCompare(second.title)
            if names != .orderedSame { return names == .orderedAscending }
            return first.rows[0].id.task.contractString < second.rows[0].id.task.contractString
        }
    }
}

extension Priority {
    var barCount: Int {
        switch self {
        case .low: 1
        case .normal: 2
        case .high: 3
        }
    }
}
