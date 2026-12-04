import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

@MainActor
@Suite("Activity")
struct ActivityModelTests {
    @Test("Important uses the registry and Everything keeps all events, newest first with their times")
    func filters() async {
        let events = EventType.allCases.enumerated().map { index, type in Self.event(index + 1, type: type) }
        let server = Server(events: events)
        let model = ActivityModel(api: server.api)
        await model.load()

        let important = Set(ContractLists.importantEventTypes)
        let expected = events.reversed().filter { important.contains($0.type) }
        #expect(model.entries.map(\.seq) == expected.map(\.seq))
        #expect(model.entries.map(\.at) == expected.map(\.at))
        model.filter = .everything
        #expect(model.entries.map(\.seq) == events.reversed().map(\.seq))
        #expect(model.entries.map(\.at) == events.reversed().map(\.at))
        #expect(server.windows.value == [0])
        #expect(!model.hasEarlier)
    }

    @Test("a board watermark anchors the first 500 and earlier windows meet without gaps or duplicates")
    func windows() async {
        let server = Server(events: (1...1040).map { Self.event($0) })
        let model = ActivityModel(api: server.api)
        await model.load()
        #expect(model.entries.map(\.seq) == Array((541...1040).reversed()))
        #expect(model.hasEarlier)

        await model.showEarlier()
        #expect(model.entries.map(\.seq) == Array((41...1040).reversed()))
        #expect(model.hasEarlier)

        await model.showEarlier()
        #expect(model.entries.map(\.seq) == Array((1...1040).reversed()))
        #expect(!model.hasEarlier)
        await model.showEarlier()
        #expect(server.windows.value == [540, 40, 0])
        #expect(server.windowLimits.value == [500, 500, 500])
    }

    @Test("the first window is bounded by its board watermark even when a newer event is already on the server")
    func initialWindowHasAnUpperBound() async {
        let server = Server(events: (1...12).map { Self.event($0) }, boardSeq: 10)
        let model = ActivityModel(api: server.api)
        await model.load()
        #expect(model.entries.map(\.seq) == Array((1...10).reversed()))
        #expect(server.windows.value == [0])
        #expect(!model.hasEarlier)
    }

    @Test("loading an earlier window preserves the shared live tail and ignores a replay below the anchor")
    func keepsLiveTailWhilePaging() async throws {
        let server = Server(events: (1...510).map { Self.event($0) })
        let earlierRequested = Locked(false)
        let allowEarlier = Locked(false)
        let live = Locked(false)
        // The earlier window's gate is armed only once the first window has
        // been read, so a first read that asked from the start of the log
        // cannot wait on a gate the test opens later.
        let armed = Locked(false)
        let firstWindows = Locked<[Int]>([])
        let events = server.events
        server.api.script {
            $0.events = { after, limit, wait in
                if wait != nil {
                    try await ShellFixtures.waitForActivity("the live tail's event") { live.value && after < 511 }
                    return Self.page(events + [Self.event(511)], after: after, limit: limit)
                }
                guard armed.value else {
                    firstWindows.update { $0.append(after) }
                    return Self.page(events, after: after, limit: limit)
                }
                if after == 0 {
                    earlierRequested.update { $0 = true }
                    try await ShellFixtures.waitForActivity("the earlier window") { allowEarlier.value }
                }
                return Self.page(events, after: after, limit: limit)
            }
        }
        let feed = EventFeed(owner: server.api)
        let model = ActivityModel(api: server.api)
        model.attach(to: feed)
        defer { model.detach(); feed.stop() }
        await model.load()
        try #require(firstWindows.value == [10], "the first window is the last 500 events: \(firstWindows.value)")
        armed.value = true
        try #require(model.hasEarlier)
        let earlier = Task { await model.showEarlier() }
        defer { earlier.cancel() }

        try #require(await ShellFixtures.eventually { earlierRequested.value })
        feed.noteRead(asOfSeq: 9)
        live.update { $0 = true }
        try #require(await ShellFixtures.eventually { model.entries.first?.seq == 511 })
        #expect(model.entries.map(\.seq) == Array((11...511).reversed()))
        allowEarlier.update { $0 = true }
        await earlier.value

        #expect(model.entries.map(\.seq) == Array((1...511).reversed()))
        #expect(!model.hasEarlier)
    }

    @Test("task rows use TaskLog words, prefix the current title and forget a deleted title")
    func taskTitles() async throws {
        let named = UUID()
        let deleted = UUID()
        let events = [
            Self.event(1, taskID: named),
            Self.event(2, taskID: deleted),
            Self.event(3, taskID: deleted, type: .contentDeleted),
            Self.event(4, type: .workspaceSettingsChanged),
        ]
        let server = Server(events: events, tasks: [
            BoardTask(task: TaskSummary(id: named, title: "Send the report", state: .done)),
            BoardTask(task: TaskSummary(id: deleted, title: "", state: .done)),
        ])
        let model = ActivityModel(api: server.api)
        await model.load()

        let sentences = Dictionary(uniqueKeysWithValues:
            TaskLog.entries(events: events, names: [], criteria: []).map { ($0.seq, $0.text) })
        let actual = Dictionary(uniqueKeysWithValues: model.entries.map { ($0.seq, $0.text) })
        let namedSentence = try #require(sentences[1])
        let oldSentence = try #require(sentences[2])
        let deletedSentence = try #require(sentences[3])
        #expect(actual[1] == "Send the report: " + namedSentence)
        #expect(actual[2] == "a deleted task: " + oldSentence)
        #expect(actual[3] == "a deleted task: " + deletedSentence)
        #expect(actual[4] == sentences[4])
    }

    @Test("Everything shows current account names after load and credential events")
    func credentialNames() async throws {
        let account = UUID()
        func row(_ name: String) -> CredentialWithReading {
            CredentialWithReading(credential: Credential(id: account, provider: .claude, name: name, position: 1),
                                  reading: nil)
        }
        let renamed = Self.event(1, type: .credentialRenamed, subjectID: account)
        let moved = Self.event(2, type: .credentialOrderChanged, subjectID: account)
        let live = Locked(false)
        let initial = row("Initial name")
        let current = row("Current name")
        let server = Server(events: [renamed])
        server.api.script {
            $0.credentials = {
                live.value ? CredentialsList(credentials: [current], asOfSeq: 2)
                           : CredentialsList(credentials: [initial], asOfSeq: 1)
            }
            $0.events = { after, limit, wait in
                if wait != nil { try await ShellFixtures.waitForActivity("the live tail's event") { live.value && after < 2 } }
                return Self.page(live.value ? [renamed, moved] : [renamed], after: after, limit: limit)
            }
        }
        let feed = EventFeed(owner: server.api)
        let model = ActivityModel(api: server.api)
        model.attach(to: feed)
        defer { model.detach(); feed.stop() }
        model.filter = .everything
        await model.load()
        #expect(model.entries.map(\.text) == ["You renamed Initial name."])

        live.update { $0 = true }
        #expect(await ShellFixtures.eventually { model.entries.first?.text == "You moved Current name in the handoff order." })
        #expect(model.entries.map(\.text) == ["You moved Current name in the handoff order.", "You renamed Current name."])
    }

    @Test("Activity names the creating agent and says when a task goes back after Deliver is turned off")
    func agentTaskEvents() async {
        let task = UUID()
        let builder = AgentFixtures.seat(AgentFixtures.builderID, name: "Builder One")
        let events = [
            TaskScreenFixtures.event(.taskCreated, seq: 1, taskID: task, actorKind: .owner),
            TaskScreenFixtures.event(.taskCreated, seq: 2, taskID: task, actor: builder.id),
            TaskScreenFixtures.event(.taskClaimed, seq: 3, taskID: task, actor: builder.id),
            TaskScreenFixtures.event(.taskReleased, seq: 4, taskID: task, actorKind: .owner,
                                     payload: ["reason": .string("deliver_turned_off"), "wait_cause": .null]),
        ]
        let server = Server(events: events)
        server.api.script { $0.seats = { SeatsList(seats: [builder], asOfSeq: 4) } }
        let model = ActivityModel(api: server.api)
        model.filter = .everything
        await model.load()
        let prefix = ActivityCopy.taskPrefix.filled(["title": ActivityCopy.aTask.text])
        #expect(model.entries.map(\.text) == [
            "Builder One was not allowed to hand tasks in any more, so the task went back to Ready.",
            "Builder One took the task.", "Builder One added the task.", "You added the task.",
        ].map { "\(prefix) \($0)" })
    }

    @Test("Activity renders the note for its own event after the item closes and erases it after project deletion")
    func retainedOwnerNotes() async throws {
        let project = UUID(), item = UUID(), noteID = UUID(), workspace = UUID()
        let time = Date(timeIntervalSinceReferenceDate: 1)
        let added = EventRecord(id: UUID(), workspaceID: workspace, seq: 1, at: time, type: .inboxNoteAdded,
                                actorKind: .owner, projectID: project, subjectKind: .inboxItem, subjectID: item,
                                payload: ["note_id": .string(noteID.contractString)])
        let resolved = EventRecord(id: UUID(), workspaceID: workspace, seq: 2, at: time, type: .inboxResolved,
                                   actorKind: .owner, projectID: project, subjectKind: .inboxItem, subjectID: item)
        let deleted = EventRecord(id: UUID(), workspaceID: workspace, seq: 3, at: time, type: .contentDeleted,
                                  actorKind: .owner, projectID: project)
        for events in [[added, resolved], [added, resolved, deleted]] {
            let server = Server(events: events)
            var json = try #require(JSONSerialization.jsonObject(with: LeverageJSON.encoder().encode(
                EventsPage(events: events, nextAfterSeq: events.count))) as? [String: Any])
            json["notes"] = [["id": noteID.contractString, "inbox_item_id": item.contractString,
                              "text": "Use the sample workspace.", "created_at": "2026-12-01T01:00:00Z"]]
            let page = try LeverageJSON.decoder().decode(EventsPage.self, from: JSONSerialization.data(withJSONObject: json))
            server.api.script { $0.events = { _, _, _ in page } }
            let model = ActivityModel(api: server.api)
            model.filter = .everything
            await model.load()
            let sentence = try #require(model.entries.first { $0.id == added.id }?.text)
            #expect(sentence.contains("Use the sample workspace.") == (events.count == 2))
        }
    }

    private nonisolated static func event(
        _ seq: Int, taskID: UUID? = nil, type: EventType = .taskCreated, subjectID: UUID? = nil
    ) -> EventRecord {
        EventRecord(id: UUID(), workspaceID: UUID(), seq: seq, at: Date(timeIntervalSinceReferenceDate: Double(seq)),
                    type: type, actorKind: .owner, taskID: taskID,
                    subjectKind: subjectID == nil ? nil : .credential, subjectID: subjectID)
    }

    private nonisolated static func page(_ events: [EventRecord], after: Int, limit: Int?) -> EventsPage {
        let window = Array(events.lazy.filter { $0.seq > after }.prefix(limit ?? 100))
        return EventsPage(events: window, nextAfterSeq: window.last?.seq ?? after)
    }

    private struct Server {
        let api = FakeOwnerAPI()
        let events: [EventRecord]
        let windows = Locked<[Int]>([])
        let windowLimits = Locked<[Int?]>([])

        init(events: [EventRecord], boardSeq: Int? = nil, tasks: [BoardTask] = []) {
            self.events = events
            let asOf = boardSeq ?? events.last?.seq ?? 0
            let windows = windows
            let windowLimits = windowLimits
            api.script {
                $0.board = { Board(tasks: tasks, asOfSeq: asOf, reviewerSeatExists: false) }
                $0.seats = { SeatsList(seats: [], asOfSeq: asOf) }
                $0.events = { after, limit, _ in
                    windows.update { $0.append(after) }
                    windowLimits.update { $0.append(limit) }
                    return ActivityModelTests.page(events, after: after, limit: limit)
                }
            }
        }
    }
}

private extension ShellFixtures {
    /// Holds a fake's answer until the test opens its gate, the reader is
    /// cancelled, or `testLimit` has passed. In a parallel run the test can
    /// spend tens of seconds on the main actor's queue before it opens the
    /// gate, so the hold is as long as a test may take; past it the test is
    /// broken, and the hold records why and fails the read.
    static func waitForActivity(_ what: String, _ condition: @Sendable () -> Bool) async throws {
        let limit = testLimit
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("The fake held \(what) for \(limit) and the test never opened its gate")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
