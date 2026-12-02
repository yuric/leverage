import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing
@testable import LeverageApp

@MainActor
@Suite("Agent floor")
struct AgentFloorModelTests {
    @Test("reading uses the Mac's local midnight again after midnight without sending a command")
    func refreshesFromLocalMidnight() async throws {
        let localZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = localZone
        let midnight = try #require(ISO8601DateFormatter().date(from: "2026-12-01T08:00:00Z"))
        let clock = Locked(midnight.addingTimeInterval(-1))
        let owner = FakeOwnerAPI()
        owner.script { script in
            script.agentFloor = { since in
                let afterMidnight = since == midnight
                return try Self.floor(afterMidnight ? "working" : "not_connected", done: afterMidnight ? 0 : 6)
            }
        }
        let model = AgentFloorModel(api: owner, now: { clock.value }, calendar: { calendar })
        let reading = Task { await model.keepCurrent(every: .milliseconds(10)) }
        defer { reading.cancel() }

        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { model.floor?.done == 6 })
        #expect(model.floor?.cards.first?.state == .notConnected)
        clock.update { $0 = midnight }
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { model.floor?.done == 0 })
        #expect(model.floor?.cards.first?.state == .working)
        let calls = owner.calls
        #expect(calls.count >= 2)
        #expect(calls.allSatisfy { $0.operation == .getAgentFloor && $0.key == nil })
        #expect(calls.first?.query["since"] == LeverageJSON.string(from: midnight.addingTimeInterval(-86_400)))
        #expect(calls.last?.query["since"] == LeverageJSON.string(from: midnight))
    }

    @Test("the production refresh brings in a committed claim and a connection boundary")
    func refreshesWhileOpen() async throws {
        let owner = FakeOwnerAPI()
        let committed = Locked(false)
        let expired = Locked(false)
        owner.script { script in
            script.agentFloor = { _ in
                if expired.value { return try Self.floor("not_connected", done: 0) }
                if committed.value { return try Self.floor("working", done: 0) }
                return try Self.floor("idle", done: 0)
            }
        }
        let model = AgentFloorModel(api: owner)
        let reading = Task { await model.keepCurrent() }
        defer { reading.cancel() }
        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) { model.floor?.cards.first?.state == .idle })

        committed.value = true
        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) { model.floor?.cards.first?.state == .working })

        expired.value = true
        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) { model.floor?.cards.first?.state == .notConnected })
        reading.cancel()
        await reading.value
        let reads = owner.calls.count
        #expect(reads >= 3)
        try await Task.sleep(for: .milliseconds(20))
        #expect(owner.calls.count == reads)
    }

    @Test("the card keeps the time of the oldest wait distinct from the elapsed time on its task")
    func showsWaitingAndElapsed() throws {
        let floor = try Self.floor("waiting_on_you", done: 6)
        let card = try #require(floor.cards.first)
        let view = AgentFloorCardPresentation(card: card, asOf: floor.asOf)
        #expect(view.waitLine == "Waiting for 5 minutes")
        #expect(view.workLine == "On this task for 15 minutes")
        #expect(view.progressLine == "2 of 3 criteria passed")
        #expect(view.spendLine == "Reported spend $1.43")
        #expect(view.moreItemsLine == "2 more items need you")
        #expect(view.waitReasonLine == "Paused by you")
        #expect(view.projectLine == "No project")
        #expect(view.criterion == "Check totals")
        #expect(view.progress == 2.0 / 3.0)
    }

    @Test("the floor keeps the original item binding when its oldest wait changes while confirming")
    func floorPickKeepsOriginalItem() async throws {
        let owner = FakeOwnerAPI()
        let needsYou = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in })
        var oldest = NeedsYouFixtures.pastRound(seq: 4)
        oldest.revision = 2
        oldest.solutions = [
            InboxSolution(choice: .cancel, text: "Cancel the task."),
            InboxSolution(choice: .other, text: "Other")
        ]
        let floor = AgentFloorModel(api: owner)
        let initial = try Self.floor("waiting_on_you", done: 0, oldest: oldest)
        let replacement = try Self.floor("waiting_on_you", done: 0, oldest: NeedsYouFixtures.pastRound(seq: 5))
        let latest = Locked(initial)
        owner.script {
            $0.agentFloor = { _ in latest.value }
            $0.submitSolution = { _, key in .refused(
                Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value, command: .cancel) }
        }
        await floor.load()
        let card = try #require(floor.floor?.cards.first)
        let options = try #require(AgentFloorCardPresentation(card: card, asOf: initial.asOf).inlineOptions(model: needsYou))
        #expect(options.sourceID == card.id)
        #expect(options.row.solutions.map(\.text) == ["Cancel the task.", "Other"])
        await needsYou.pick(number: 1, on: options.row, sourceID: options.sourceID)
        latest.value = replacement
        await floor.load()
        #expect(floor.floor?.cards.first?.oldestItem?.id != oldest.id)
        await needsYou.confirmSolution()
        let call = try #require(owner.calls.last { $0.operation == .cancelTask })
        #expect(call.body?["binding"]?["item_id"] == .string(oldest.id.contractString))
        #expect(call.body?["binding"]?["revision"] == .number(2))
        #expect(needsYou.failure(for: oldest.id) != nil)
    }

    @Test("FR-121 Replying in chat shows elapsed time alone and beside existing work")
    func replyLine() throws {
        let working = try Self.floor("working", done: 0, replying: true)
        let replying = try Self.floor("replying_in_chat", done: 0, holdingTask: false, replying: true)
        let workingCard = try #require(working.cards.first)
        let replyingCard = try #require(replying.cards.first)
        let workingView = AgentFloorCardPresentation(card: workingCard, asOf: working.asOf)
        let replyingView = AgentFloorCardPresentation(card: replyingCard, asOf: replying.asOf)
        #expect(workingCard.state == .working)
        #expect(workingView.workLine == "On this task for 15 minutes")
        #expect(workingView.replyLine == "Replying in chat for 2 minutes")
        #expect(replyingCard.state == .replyingInChat)
        #expect(replyingView.workLine == nil)
        #expect(replyingView.replyLine == "Replying in chat for 2 minutes")
    }

    @Test("waiting controls name their agent for VoiceOver")
    func waitingControlLabels() throws {
        let floor = try Self.floor("waiting_on_you", done: 0)
        let view = AgentFloorCardPresentation(card: try #require(floor.cards.first), asOf: floor.asOf)
        #expect(view.actionLabel(.openItem) == "Open in Needs you for Builder")
        #expect(view.actionLabel(.openTask) == "Open task for Builder")
    }

    @Test("an available builder's empty card shows its next build line", arguments: [
        ("idle", true), ("paused", false), ("stopped", false),
        ("not_connected", false), ("not_connected_yet", false)
    ])
    func offersNextBuild(state: String, expected: Bool) throws {
        let floor = try Self.floor(state, done: 0, holdingTask: false)
        let card = try #require(floor.cards.first)
        #expect(card.work == nil)
        #expect(AgentFloorCardPresentation(card: card, asOf: floor.asOf).showsNextTask == expected)
    }

    @Test("the floor draws in both appearances and preserves the cards when a read fails")
    func renders() async throws {
        let owner = FakeOwnerAPI()
        let floor = AgentFloorModel(api: owner)
        let roster = RosterModel(api: owner, noteRead: { _ in })
        let content = AgentFloorContent(
            floor: floor, roster: roster, needsYou: NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in }),
            connect: {}, openCredentials: {}, openTask: { _ in }, openItem: { _ in })
        #expect(AgentFixtures.draws(content))

        let empty = try LeverageJSON.decoder().decode(AgentFloor.self, from: Data("""
            {"cards":[],"disabled_seats":[],"counts":[],"reported_spend":0,"done":0,"as_of":"2026-12-01T08:15:00Z"}
            """.utf8))
        owner.script { $0.agentFloor = { _ in empty } }
        await floor.load()
        #expect(AgentFixtures.draws(content))

        let loaded = try Self.floor("waiting_on_you", done: 6)
        owner.script { $0.agentFloor = { _ in loaded } }
        await floor.load()
        #expect(floor.summary == "1 waiting on you · Reported spend today $14.62 · 6 done today")
        #expect(AgentFixtures.draws(content.environment(\.colorScheme, .light)))
        #expect(AgentFixtures.draws(content.environment(\.colorScheme, .dark)))

        let card = try #require(loaded.cards.first)
        roster.askToRemove(card.id, name: card.seat.name)
        #expect(roster.pendingRemoval?.id == card.id)
        #expect(AgentFixtures.draws(content))

        roster.cancelRemoval()
        let checker = try Self.floor("idle", done: 0, role: .orchestrator)
        owner.script { $0.agentFloor = { _ in checker } }
        await floor.load()
        let checkerCard = try #require(checker.cards.first)
        #expect(AgentFloorCardPresentation(card: checkerCard, asOf: checker.asOf).rosterRow.notTestedNote ==
                "Not tested for checking tasks.")
        #expect(AgentFixtures.draws(content.environment(\.colorScheme, .light)))
        #expect(AgentFixtures.draws(content.environment(\.colorScheme, .dark)))

        owner.script { $0.agentFloor = { _ in throw URLError(.cannotConnectToHost) } }
        await floor.load()
        #expect(floor.state == .failed(.cannotReach))
        #expect(floor.floor == checker)
        #expect(AgentFixtures.draws(content))
    }

    @Test("Change opens the existing permission form for a turned-off agent")
    func changesDisabledAgent() async {
        let disabled = AgentFixtures.seat(AgentFixtures.ownID, name: "Turned-off agent", enabled: false)
        let owner = AgentFixtures.owner(seats: SeatsList(seats: [disabled], asOfSeq: 1))
        let roster = RosterModel(api: owner, noteRead: { _ in })

        await roster.prepareChange(disabled.id)

        #expect(roster.changing?.name == disabled.name)
        #expect(roster.changing?.enabled == false)
        #expect(roster.changing?.permissions == disabled.permissions)
        #expect(owner.calls.allSatisfy { $0.key == nil })
    }

    nonisolated private static func floor(_ state: String, done: Int, role: SeatRole = .builder,
                                          holdingTask: Bool? = nil, oldest: InboxItem? = nil, replying: Bool = false) throws -> AgentFloor {
        let item = try oldest.map { String(decoding: try LeverageJSON.encoder().encode($0), as: UTF8.self) } ?? "null"
        let task = """
            {"kind":"task","task":{"id":"00000000-0000-4000-8000-000000000002",
                    "title":"Ship the report","project_id":null,"project_name":null},
                    "started_at":"2026-12-01T08:00:00Z","criterion":"Check totals",
                    "passed":2,"total":3,"spent":1.426}
            """
        return try LeverageJSON.decoder().decode(AgentFloor.self, from: Data("""
            {"cards":[{
              "seat":{"id":"00000000-0000-4000-8000-000000000001","name":"Builder",
                      "provider":"claude","role":"\(role.rawValue)","enabled":true,"paused":false,"wanted_running":false,
                      "permissions":{"work":true,"deliver":true,"create":true},
                      "last_polled_at":"2026-12-01T08:10:00Z","present":\(state != "not_connected")},
              "state":"\(state)","since":"2026-12-01T08:10:00Z",
              "work":\((holdingTask ?? (state != "idle")) ? task : "null"),
              "next_build_task":null,
              "open_mention_attempt_id":\(replying ? "\"00000000-0000-4000-8000-000000000004\"" : "null"),
              "reply_started_at":\(replying ? "\"2026-12-01T08:13:00Z\"" : "null"),
              "waiting_for_credential_id":null,"credential_name":null,"reset_at":null,
              "wait_reason":"owner_hold","oldest_item":\(item),"more_items":2
            }],"disabled_seats":[{"id":"00000000-0000-4000-8000-000000000003","name":"Turned-off agent"}],
            "counts":[{"state":"\(state)","count":1},{"state":"paused","count":0}],"reported_spend":14.62,"done":\(done),
            "as_of":"2026-12-01T08:15:00Z"}
            """.utf8))
    }
}
