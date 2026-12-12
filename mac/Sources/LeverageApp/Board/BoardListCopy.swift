import Foundation
import LeverageKit

enum BoardListCopy: OwnerFacingCopy {
    case layout, board, list, grouping, sorting, noGrouping, state, title, priority, labels, timeInState, lastChange, spend
    case noLabel, noProject, noAgent, unknownTime, noTasks, agentName, openTask, selectTask
    case low, normal, high, expand, collapse

    var text: String {
        switch self {
        case .layout: "Layout"
        case .board: "Board"
        case .list: "List"
        case .grouping: "Group by"
        case .sorting: "Sort by"
        case .noGrouping: "No grouping"
        case .state: "State"
        case .title: "Title"
        case .priority: "Priority"
        case .labels: "Labels"
        case .timeInState: "Time in state"
        case .lastChange: "Last change"
        case .spend: "Spend"
        case .noLabel: "No label"
        case .noProject: "No project"
        case .noAgent: "No agent"
        case .unknownTime: "Unknown"
        case .noTasks: "No matching tasks"
        case .agentName: "Agent: {name}"
        case .openTask: "Open task"
        case .selectTask: "Select task"
        case .expand: "Show task details"
        case .collapse: "Hide task details"
        case .low: "Low"
        case .normal: "Normal"
        case .high: "High"
        }
    }

    static func layout(_ value: ViewLayout) -> String { (value == .board ? Self.board : .list).text }

    static func grouping(_ value: ViewGrouping) -> String {
        switch value {
        case .none: Self.noGrouping.text
        case .state: Self.state.text
        case .project: BoardCopy.projectFilter.text
        case .agent: BoardCopy.agentFilter.text
        case .label: Self.labels.text
        case .priority: Self.priority.text
        }
    }

    static func sorting(_ value: ViewSorting) -> String {
        switch value {
        case .priority: Self.priority.text
        case .timeInState: Self.timeInState.text
        case .lastChange: Self.lastChange.text
        case .spend: Self.spend.text
        }
    }

    static func priority(_ value: Priority) -> String {
        switch value {
        case .low: Self.low.text
        case .normal: Self.normal.text
        case .high: Self.high.text
        }
    }
}
