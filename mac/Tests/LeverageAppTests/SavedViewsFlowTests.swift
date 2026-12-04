import Foundation
import LeverageKit
import LeverageTestSupport
import Observation
import Testing

@testable import LeverageApp

@MainActor
struct SavedViewsFlowTests {
    private func view(_ name: String, position: Int = 0, filters: ViewFilters = ViewFilters()) -> SavedView {
        .init(id: UUID(), name: name, position: position, filters: filters, layout: .list, grouping: .label, sorting: .spend)
    }

    @Test func editingLegacyViewFiltersRequiresTheApprovedWriteBounds() throws {
        let ids = (0..<201).map { _ in UUID() }
        let old = view(String(repeating: "é", count: 201), filters: ViewFilters(projectIDs: ids))
        var draft = ViewEditorDraft(view: old)
        #expect(draft.request?.name == nil)
        draft.name = " " + String(repeating: "é", count: 200) + " "
        #expect(draft.request?.name == nil)
        draft.filters.projectIDs.removeLast()
        let request = try #require(draft.request)
        #expect(request.name == String(repeating: "é", count: 200))
        #expect(request.filters.projectIDs.count == 200)
        #expect(request.id == old.id)
        draft.name = old.name
        #expect(draft.request?.name == nil)
    }

    @Test func openingUsesTheServerTasksAndTheSameDistinctCountWithoutWriting() async throws {
        let owner = FakeOwnerAPI()
        let view = view("Blocked", filters: ViewFilters(hasOpenBlockedTag: true))
        let task = BoardTask(task: TaskScreenFixtures.summary(.ready))
        let current = ViewWithCount(view: view, count: 1)
        let earlier = ViewWithCount(view: view, count: 4)
        let asOf = Date(timeIntervalSince1970: 223_000)
        owner.script {
            $0.views = { .init(views: [earlier]) }
            $0.viewTasks = { id in
                #expect(id == view.id)
                return .init(view: current, tasks: [task], asOf: asOf)
            }
        }
        let model = SavedViewsModel(api: owner)
        await model.refresh()
        await model.select(view.id)
        #expect(model.selected?.tasks.map(\.task.id) == [task.task.id])
        #expect(model.selected?.asOf == asOf)
        #expect(model.views.first?.count == 1)
        #expect(owner.calls.map(\.operation) == [.listViews, .getViewTasks])
    }

    /// Records the instant the model's change to `count` happens, so that a
    /// test that resumes late does not count the delay against the model.
    private static func recordWhenApplied(
        _ model: SavedViewsModel, count: Int, into instant: Locked<ContinuousClock.Instant?>
    ) {
        let changedAt = Locked<ContinuousClock.Instant?>(nil)
        withObservationTracking {
            _ = model.selected?.view.count
        } onChange: {
            changedAt.value = ContinuousClock.now
            Task { @MainActor in
                if model.selected?.view.count == count, instant.value == nil {
                    instant.value = changedAt.value
                } else if instant.value == nil {
                    recordWhenApplied(model, count: count, into: instant)
                }
            }
        }
    }

    @Test func viewsFollowCommittedEventsAndTimeThresholdsWithoutAnEvent() async throws {
        let owner = FakeOwnerAPI()
        let saved = view("No change for a day", filters: ViewFilters(minimumHoursInState: 24))
        // A view that is not selected: its row shows the list's own count,
        // where the selected row shows the count of the selected view's read.
        let other = view("Ready", position: 1)
        let task = BoardTask(task: TaskScreenFixtures.summary(.working))
        let count = Locked(0)
        let replies = Locked(0)
        let signal = Locked(false)
        let event = TaskScreenFixtures.event(.taskLabelsChanged, seq: 2, taskID: task.task.id)
        owner.script {
            $0.views = {
                .init(views: [.init(view: saved, count: count.value), .init(view: other, count: count.value + 10)])
            }
            $0.viewTasks = { _ in
                let read = count.value
                let reply = replies.update { $0 += 1; return $0 }
                return .init(view: .init(view: saved, count: read), tasks: read == 0 ? [] : [task],
                             asOf: Date(timeIntervalSince1970: TimeInterval(100 + reply)))
            }
            $0.events = { after, _, _ in
                try await Task.sleep(for: .milliseconds(10))
                if signal.value && after < 2 { return EventsPage(events: [event], nextAfterSeq: 2) }
                return EventsPage(events: [], nextAfterSeq: after)
            }
        }
        let model = SavedViewsModel(api: owner)
        let feed = EventFeed(owner: owner)
        let otherCount = { model.views.first { $0.view.id == other.id }?.count }
        await model.select(saved.id)
        let initial = try #require(model.selected)
        #expect(initial.view.count == 0)
        let watched = Task { await model.watch(feed: feed) }
        defer { watched.cancel(); feed.stop() }
        try #require(await ShellFixtures.eventually(timeout: .seconds(3)) {
            model.selected.map { $0.asOf > initial.asOf && $0.view.count == 0 } == true
                && model.views.first?.count == 0 && otherCount() == 10
        })
        feed.noteRead(asOfSeq: 1)
        let appliedAt = Locked<ContinuousClock.Instant?>(nil)
        Self.recordWhenApplied(model, count: 1, into: appliedAt)
        let committed = ContinuousClock.now
        count.value = 1
        signal.value = true
        // The patient wait is for the test's own setup; FR-153's five seconds
        // is a limit whose shortness this test checks, so it is not scaled.
        let followed = await ShellFixtures.eventually(timeout: .seconds(5)) {
            feed.revision != 0 && model.selected?.view.count == 1 && appliedAt.value != nil && otherCount() == 11
        }
        #expect(followed)
        let applied = try #require(appliedAt.value, "the refreshed state was applied")
        #expect(applied - committed < .seconds(5), "tasks and count follow a committed event within 5 seconds (FR-153)")
        #expect(feed.revision == 1)
        #expect(model.views.first?.count == 1)
        #expect(otherCount() == 11, "the list read again on the event")
        #expect(model.selected?.tasks.count == 1)
        watched.cancel()
        await watched.value
        let afterEvent = try #require(model.selected)
        let timingOnly = Task { await model.watch(feed: feed, refreshEvery: .milliseconds(80)) }
        defer { timingOnly.cancel() }
        try #require(await ShellFixtures.eventually(timeout: .seconds(3)) {
            model.selected.map { $0.asOf > afterEvent.asOf && $0.view.count == 1 } == true
                && model.views.first?.count == 1 && otherCount() == 11
        })
        count.value = 0
        // The list's count and the selected view's read are two reads: wait
        // for both, not only the one that answers first. The selected row
        // shows the selected read's count, so only the other row shows that
        // the list was read again.
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) {
            model.selected?.view.count == 0 && model.views.first?.count == 0 && otherCount() == 10
        }, "the other view's count: \(String(describing: otherCount()))")
        #expect(model.selected?.tasks.isEmpty == true)
        #expect(feed.revision == 1)
        #expect(SavedViewsModel.refreshEvery <= .seconds(60))
    }

    @Test(arguments: [true, false])
    func aRefreshKeepsACompletedSelectionWhileIgnoringAnOlderLateReply(selectionRepliesFirst: Bool) async throws {
        let owner = FakeOwnerAPI()
        let saved = view("Waiting on you")
        let task = BoardTask(task: TaskScreenFixtures.summary(.working))
        let requested = Locked(0)
        let completeSelection = AsyncStream<Void>.makeStream()
        let completeRefresh = AsyncStream<Void>.makeStream()
        owner.script {
            $0.views = { .init(views: [.init(view: saved, count: 1)]) }
            $0.viewTasks = { id in
                #expect(id == saved.id)
                let read = requested.update { $0 += 1; return $0 }
                let gate = read == 1 ? completeSelection.stream : completeRefresh.stream
                for await _ in gate {}
                return .init(view: .init(view: saved, count: read - 1), tasks: read == 1 ? [] : [task],
                             asOf: Date(timeIntervalSince1970: TimeInterval(read)))
            }
        }
        let model = SavedViewsModel(api: owner)
        let selection = Task { await model.select(saved.id) }
        defer { completeSelection.continuation.finish(); selection.cancel() }
        try #require(await ShellFixtures.eventually(timeout: .seconds(3)) { requested.value == 1 })
        let refresh = Task { await model.refresh() }
        defer { completeRefresh.continuation.finish(); refresh.cancel() }
        try #require(await ShellFixtures.eventually(timeout: .seconds(3)) { requested.value == 2 })

        if selectionRepliesFirst {
            completeSelection.continuation.finish()
            await selection.value
            #expect(model.selected?.view.count == 0)
            completeRefresh.continuation.finish()
            await refresh.value
        } else {
            completeRefresh.continuation.finish()
            await refresh.value
            completeSelection.continuation.finish()
            await selection.value
        }
        #expect(model.selected?.tasks.map(\.task.id) == [task.task.id])
        #expect(model.selected?.view.count == 1)
        #expect(model.views.first?.count == 1)
    }

    @Test(arguments: [true, false])
    func aFailedCountRefreshKeepsTheLatestSuccessfulCount(firstRepliesFirst: Bool) async throws {
        let owner = FakeOwnerAPI()
        let saved = view("Ready")
        let requested = Locked(0)
        let finishFirst = AsyncStream<Void>.makeStream()
        let finishSecond = AsyncStream<Void>.makeStream()
        owner.script {
            $0.views = {
                let request = requested.update { $0 += 1; return $0 }
                if request == 1 {
                    for await _ in finishFirst.stream {}
                    return .init(views: [.init(view: saved, count: 7)])
                }
                for await _ in finishSecond.stream {}
                throw URLError(.networkConnectionLost)
            }
        }
        let model = SavedViewsModel(api: owner)
        let first = Task { await model.refresh() }
        defer { finishFirst.continuation.finish(); first.cancel() }
        try #require(await ShellFixtures.eventually(timeout: .seconds(3)) { requested.value == 1 })
        let second = Task { await model.refresh() }
        defer { finishSecond.continuation.finish(); second.cancel() }
        try #require(await ShellFixtures.eventually(timeout: .seconds(3)) { requested.value == 2 })

        if firstRepliesFirst {
            finishFirst.continuation.finish()
            await first.value
            #expect(model.views.first?.count == 7)
            finishSecond.continuation.finish()
            await second.value
        } else {
            finishSecond.continuation.finish()
            await second.value
            finishFirst.continuation.finish()
            await first.value
        }
        #expect(model.listFailure != nil)
        #expect(model.views.first?.count == 7)
    }

    @Test func aSelectionChangeCannotAdoptThePreviousViewsSlowRead() async throws {
        let owner = FakeOwnerAPI()
        let older = view("Older")
        let newer = view("Newer")
        let started = Locked(false)
        let release = Locked(false)
        owner.script {
            $0.viewTasks = { id in
                if id == older.id {
                    started.value = true
                    while !release.value { try await Task.sleep(for: .milliseconds(5)) }
                }
                return .init(view: .init(view: id == older.id ? older : newer, count: 0),
                             tasks: [], asOf: Date(timeIntervalSince1970: 0))
            }
        }
        let model = SavedViewsModel(api: owner)
        let pending = Task { await model.select(older.id) }
        defer { release.value = true; pending.cancel() }
        try #require(await ShellFixtures.eventually(timeout: .seconds(3)) { started.value })
        await model.select(newer.id)
        release.value = true
        await pending.value
        #expect(model.selected?.view.id == newer.id)
    }

    @Test func aPartialReorderRetriesTheSameTwoViewIDsAndKeepsSavedFields() async throws {
        let owner = FakeOwnerAPI()
        let first = view("First", position: 0)
        let second = view("Second", position: 1)
        let attempt = Locked(0)
        owner.script {
            $0.views = { .init(views: [first, second].map { .init(view: $0, count: 0) }) }
            $0.saveView = { request, key in
                let number = attempt.update { $0 += 1; return $0 }
                if number == 2 { throw URLError(.networkConnectionLost) }
                return .completed(.init(viewID: request.id!), key: key.value, command: .saveView)
            }
        }
        let model = SavedViewsModel(api: owner)
        await model.refresh()
        await model.move(second.id, by: -1)
        await model.move(second.id, by: -1)
        let writes = owner.calls.filter { $0.operation == .saveView }
        #expect(Set(writes.compactMap { $0.body?["id"]?.stringValue }) == Set([first.id.contractString, second.id.contractString]))
        let retried = try #require(writes.last)
        #expect(writes.dropLast().contains { $0.body == retried.body && $0.key == retried.key })
        #expect(writes.allSatisfy { $0.body?["layout"] == .string("list") && $0.body?["sorting"] == .string("spend") })
    }
}
