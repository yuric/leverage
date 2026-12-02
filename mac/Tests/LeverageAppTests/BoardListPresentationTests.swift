import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

@MainActor
struct BoardListPresentationTests {
    private let alpha = WorkspaceLabel(id: UUID(), name: "Alpha", colour: .teal)
    private let beta = WorkspaceLabel(id: UUID(), name: "Beta", colour: .purple)
    private let now = Date(timeIntervalSince1970: 200_000)

    @Test func labelGroupsHaveDistinctCountsAndOneStableRowPerTaskPerGroup() {
        let one = card("Alpha and Beta", labels: [alpha, beta], priority: .normal)
        let two = card("Only Alpha", labels: [alpha], priority: .high)
        let three = card("No label", labels: [], priority: .low)
        let groups = BoardListGroup.make(cards: [one, two, three], grouping: .label, sorting: .priority, projects: [])
        #expect(groups.map(\.title) == ["Alpha", "Beta", "No label"])
        #expect(groups.map { $0.rows.map(\.card.id) } == [[two.id, one.id], [one.id], [three.id]])
        #expect(Set(groups.flatMap(\.rows).map(\.id)).count == 4)
    }

    @Test func listSortsByDurationLastChangeAndSpendIndependently() {
        let longest = card("Longest", stateAge: 400, changeAge: 150, spent: 1)
        let mostRecent = card("Recent", stateAge: 200, changeAge: 20, spent: 2)
        let mostSpend = card("Highest spend", stateAge: 100, changeAge: 100, spent: 4)
        func titles(_ sort: ViewSorting) -> [String] {
            BoardListGroup.make(cards: [longest, mostRecent, mostSpend], grouping: .none, sorting: sort, projects: [])
                .flatMap(\.rows).map(\.card.title)
        }
        #expect(titles(.timeInState) == ["Longest", "Recent", "Highest spend"])
        #expect(titles(.lastChange) == ["Recent", "Highest spend", "Longest"])
        #expect(titles(.spend) == ["Highest spend", "Recent", "Longest"])
        #expect(longest.timeInState(asOf: now) == "6 minutes")
        #expect(PriorityBars.activeCount(.low) == 1)
        #expect(PriorityBars.activeCount(.normal) == 2)
        #expect(PriorityBars.activeCount(.high) == 3)
    }

    @Test func anOlderBoardFallsBackToTheStateChangeWhenLastChangeIsAbsent() {
        let at = now.addingTimeInterval(-600)
        let task = TaskSummary(id: UUID(), title: "Older row", state: .ready, stateChangedAt: at)
        let card = BoardCard(task: BoardTask(task: task), seatNames: [:], reviewerSeatExists: true)
        #expect(card.lastChangedAt == at)
        #expect(card.timeInState(asOf: now) == "10 minutes")
    }

    private func card(_ title: String, labels: [WorkspaceLabel] = [], priority: Priority = .normal,
                      stateAge: Double = 0, changeAge: Double = 0, spent: Decimal = 0) -> BoardCard {
        let task = TaskSummary(id: UUID(), title: title, state: .working, spent: spent, priority: priority,
                               stateChangedAt: now.addingTimeInterval(-stateAge))
        return BoardCard(task: BoardTask(task: task, labels: labels, lastChangedAt: now.addingTimeInterval(-changeAge)),
                         seatNames: [:], reviewerSeatExists: true)
    }
}
