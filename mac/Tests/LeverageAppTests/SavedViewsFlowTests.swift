import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

@MainActor
struct SavedViewsFlowTests {
    private func view(_ name: String, position: Int = 0, filters: ViewFilters = ViewFilters()) -> SavedView {
        .init(id: UUID(), name: name, position: position, filters: filters, layout: .list, grouping: .label, sorting: .spend)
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

    @Test func viewsFollowCommittedEventsAndTimeThresholdsWithoutAnEvent() async throws {
        let owner = FakeOwnerAPI()
        let saved = view("No change for a day", filters: ViewFilters(minimumHoursInState: 24))
        let task = BoardTask(task: TaskScreenFixtures.summary(.working))
        let count = Locked(0)
        let signal = Locked(false)
        let event = TaskScreenFixtures.event(.taskLabelsChanged, seq: 2, taskID: task.task.id)
        owner.script {
            $0.views = { .init(views: [.init(view: saved, count: count.value)]) }
            $0.viewTasks = { _ in
                let read = count.value
                return .init(view: .init(view: saved, count: read), tasks: read == 0 ? [] : [task],
                             asOf: Date(timeIntervalSince1970: TimeInterval(100 + read)))
            }
            $0.events = { after, _, _ in
                try await Task.sleep(for: .milliseconds(10))
                if signal.value && after < 2 { return EventsPage(events: [event], nextAfterSeq: 2) }
                return EventsPage(events: [], nextAfterSeq: after)
            }
        }
        let model = SavedViewsModel(api: owner)
        let feed = EventFeed(owner: owner)
        let watched = Task { await model.watch(feed: feed) }
        defer { watched.cancel(); feed.stop() }
        feed.noteRead(asOfSeq: 1)
        await model.select(saved.id)
        #expect(model.selected?.view.count == 0)
        count.value = 1
        signal.value = true
        let committed = ContinuousClock.now
        while feed.revision == 0 || model.selected?.view.count != 1 {
            guard ContinuousClock.now - committed < .seconds(5) else { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(feed.revision == 1)
        #expect(model.views.first?.count == 1)
        #expect(model.selected?.tasks.count == 1)
        watched.cancel()
        await watched.value
        let timingOnly = Task { await model.watch(feed: feed, refreshEvery: .milliseconds(80)) }
        defer { timingOnly.cancel() }
        let previousReads = owner.calls.filter { $0.operation == .getViewTasks }.count
        try #require(await ShellFixtures.eventually {
            owner.calls.filter { $0.operation == .getViewTasks }.count > previousReads
        })
        count.value = 0
        let threshold = ContinuousClock.now
        while model.selected?.view.count != 0 {
            guard ContinuousClock.now - threshold < .seconds(3) else { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.views.first?.count == 0)
        #expect(model.selected?.tasks.isEmpty == true)
        #expect(feed.revision == 1)
        #expect(SavedViewsModel.refreshEvery <= .seconds(60))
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
        let deadline = ContinuousClock.now + .seconds(3)
        while !started.value && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(started.value)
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
