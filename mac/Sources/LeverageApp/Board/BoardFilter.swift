import Foundation
import LeverageKit

/// The board's unsaved filters. Saved views use the server's matching task list.
struct BoardFilter: Equatable, Sendable {
    var options: ViewFilters

    init(projectID: UUID? = nil, agentID: UUID? = nil) {
        options = ViewFilters(projectIDs: projectID.map { [$0] } ?? [], agentIDs: agentID.map { [$0] } ?? [])
    }

    var projectID: UUID? {
        get { options.projectIDs.count == 1 ? options.projectIDs.first : nil }
        set { options.projectIDs = newValue.map { [$0] } ?? [] }
    }

    var agentID: UUID? {
        get { options.agentIDs.count == 1 ? options.agentIDs.first : nil }
        set { options.agentIDs = newValue.map { [$0] } ?? [] }
    }

    func saved(showCancelled: Bool) -> ViewFilters {
        var filters = options
        if showCancelled && filters.states.isEmpty { filters.states = TaskState.allCases }
        return filters
    }

    func includesCancelled(showCancelled: Bool) -> Bool {
        options.states.isEmpty ? showCancelled : options.states.contains(.cancelled)
    }

    func matches(_ card: BoardCard, showCancelled: Bool, asOf: Date?) -> Bool {
        guard options.states.isEmpty ? (showCancelled || card.state != .cancelled) : options.states.contains(card.state),
              options.projectIDs.isEmpty || card.projectID.map(options.projectIDs.contains) == true,
              options.agentIDs.isEmpty || card.agentID.map(options.agentIDs.contains) == true,
              options.delegateSeatIDs.isEmpty || options.delegateSeatIDs.contains(card.task.delegateSeatID),
              options.labelIDs.isEmpty || card.labels.contains(where: { options.labelIDs.contains($0.id) }),
              options.priorities.isEmpty || options.priorities.contains(card.priority),
              options.waitingOnYou.map({ $0 == card.waitingOnYou }) ?? true,
              options.hasOpenBlockedTag.map({ $0 == !card.blockers.isEmpty }) ?? true else { return false }
        guard let minimum = options.minimumHoursInState else { return true }
        guard let asOf, let changed = card.stateChangedAt else { return false }
        return asOf.timeIntervalSince(changed) / 3_600 >= minimum
    }
}
