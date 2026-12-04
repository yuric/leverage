import Foundation
import LeverageKit
import Testing

@testable import LeverageApp

@MainActor
@Suite("Saved view refresh against the API", .enabled(
    if: ProcessInfo.processInfo.environment["LEVERAGE_E2E_SAVED_VIEW_REFRESH"] == "1"))
struct SavedViewsRefreshIntegrationTests {
    @Test("FR-153 saved tasks and counts follow a committed event and a threshold without an event")
    func realRefreshCadence() async throws {
        let owner = try await OwnerAppIntegrationFixture.freshOwner(email: "view-refresh@example.invalid")
        let added = try await owner.addTask(.init(title: "Review the refresh fixture", state: .ideas), key: IdempotencyKey())
        let task = try #require(try added.completedResult()).taskID
        let addedLabel = try await owner.createLabel(.init(name: "Follow up", colour: .teal), key: IdempotencyKey())
        let label = try #require(try addedLabel.completedResult()).labelID
        let labelView = try await view("Follow up", position: 3, filters: ViewFilters(labelIDs: [label]), owner: owner)

        let before = try await owner.board()
        let asOf = try #require(before.asOf)
        let row = try #require(before.tasks.first { $0.task.id == task })
        let changedAt = try #require(row.task.stateChangedAt)
        let thresholdAt = asOf.addingTimeInterval(18)
        let threshold = thresholdAt.timeIntervalSince(changedAt) / 3_600
        let timeView = try await view("Ideas in this state", position: 4,
                                     filters: ViewFilters(states: [.ideas], minimumHoursInState: threshold), owner: owner)
        let cursor = try await owner.board().asOfSeq
        let model = SavedViewsModel(api: owner)
        let feed = EventFeed(owner: owner)
        await model.refresh()
        await model.select(labelView)
        let initialLabelRead = try #require(model.selected)
        #expect(initialLabelRead.tasks.isEmpty)
        #expect(model.views.first { $0.id == labelView }?.count == 0)
        let watcher = Task { await model.watch(feed: feed) }
        defer { watcher.cancel(); feed.stop() }
        feed.noteRead(asOfSeq: cursor)
        let watcherHasRead = try await wait(for: .seconds(5), since: .now) {
            model.selected.map { $0.asOf > initialLabelRead.asOf } == true
        }
        try #require(watcherHasRead)

        let eventStart = ContinuousClock.now
        _ = try await owner.setTaskLabels(taskID: task, labelIDs: [label], key: IdempotencyKey()).completedResult()
        let matchedLabel = try await wait(for: .seconds(5), since: eventStart) {
            model.selected?.tasks.map(\.task.id) == [task]
                && model.views.first { $0.id == labelView }?.count == 1
                && feed.latestEvents.contains { $0.type == .taskLabelsChanged && $0.taskID == task }
        }
        try #require(matchedLabel)
        let eventElapsed = ContinuousClock.now - eventStart
        #expect(eventElapsed <= .seconds(5))
        print("Saved view event refresh took \(eventElapsed)")

        let lastWrite = try await owner.board().asOfSeq
        await model.select(timeView)
        let initial = try #require(model.selected)
        #expect(initial.view.id == timeView)
        #expect(initial.view.count == 0)
        #expect(initial.tasks.isEmpty)
        try #require(initial.asOf < thresholdAt)
        let timeStart = ContinuousClock.now

        let matchedTime = try await wait(for: .seconds(60), since: timeStart) {
            model.selected?.tasks.map(\.task.id) == [task] && model.views.first { $0.id == timeView }?.count == 1
        }
        #expect(matchedTime)
        let timeElapsed = ContinuousClock.now - timeStart
        // The threshold is a server instant; the API runs on this Mac, so its
        // clock and this one agree to well under a second.
        let afterThreshold = Date().timeIntervalSince(thresholdAt)
        #expect(timeElapsed <= .seconds(60))
        let refreshed = try #require(model.selected)
        #expect(refreshed.asOf >= thresholdAt)
        let events = try await owner.events(afterSeq: lastWrite, limit: 1, wait: 0)
        #expect(events.events.isEmpty)
        print("Saved view time refresh took \(timeElapsed) with no committed event")
        print("Saved view caught up \(afterThreshold.formatted(.number.precision(.fractionLength(1)))) s after the threshold passed"
            + " (poll every \(SavedViewsModel.refreshEvery); the read that matched is "
            + "\(refreshed.asOf.timeIntervalSince(thresholdAt).formatted(.number.precision(.fractionLength(1)))) s after it)")
    }

    private func view(_ name: String, position: Int, filters: ViewFilters, owner: OwnerClient) async throws -> UUID {
        let request = SaveViewRequest(name: name, position: position, filters: filters, layout: .list,
                                      grouping: .none, sorting: .timeInState)
        let reply = try await owner.saveView(request, key: IdempotencyKey())
        return try #require(try reply.completedResult()).viewID
    }

    private func wait(for duration: Duration, since start: ContinuousClock.Instant, until condition: () -> Bool) async throws -> Bool {
        while !condition() && ContinuousClock.now - start < duration {
            try await Task.sleep(for: .milliseconds(100))
        }
        return condition()
    }
}
