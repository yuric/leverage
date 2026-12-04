import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

@MainActor
@Suite("Agent floor refresh against the API", .enabled(
    if: ProcessInfo.processInfo.environment["LEVERAGE_E2E_FLOOR_REFRESH"] == "1"))
struct AgentFloorRefreshIntegrationTests {
    /// The limit FR-124 sets. Its shortness is what is tested, so it is never
    /// multiplied by the run's patience.
    private static let limit: Duration = .seconds(5)

    @Test("FR-124 a committed claim and the FR-050 connection boundary reach the open floor within 5 seconds")
    func realFloorRefresh() async throws {
        let baseURL = try OwnerAppIntegrationFixture.apiURL()
        let owner = try await OwnerAppIntegrationFixture.freshOwner(email: "floor-refresh@example.invalid")
        // No rule check may hold the claim provisional: this times a committed claim.
        for row in try await owner.listRules().rules where row.rule.enabled {
            _ = try await owner.disableRule(ruleID: row.rule.id, key: IdempotencyKey()).completedResult()
        }
        let seat = try await owner.connectSeat(
            ConnectSeatRequest(name: "Floor refresh fixture builder", role: .builder, provider: .claude),
            key: IdempotencyKey())
        let seatID = try #require(try seat.completedResult()).seatID
        let prompt = try await owner.issueLandingPrompt(seatID: seatID, connection: .http, key: IdempotencyKey())
        guard case .shown(let issued)? = try prompt.completedResult() else { throw MissingPrompt() }
        let agent = AgentClient(baseURL: baseURL, seatToken: issued.seatToken)
        _ = try await agent.join()
        // GET /v1/next records the seat's poll, so it shows connected.
        _ = try await agent.next(wait: 0)

        let title = "Build the floor refresh fixture"
        let added = try await owner.addTask(AddTaskRequest(title: title, state: .backlog), key: IdempotencyKey())
        let task = try #require(try added.completedResult()).taskID
        let contract = CompleteContractRequest(
            title: title, details: "Write the floor refresh fixture file.",
            criteria: [CriterionInput(text: "fixture.txt exists."),
                       CriterionInput(text: "An independent reviewer agrees.", kind: .review)],
            workReference: "https://example.invalid/floor-refresh-fixture")
        _ = try await owner.completeContract(taskID: task, contract, key: IdempotencyKey()).completedResult()

        let model = AgentFloorModel(api: owner)
        let reading = Task { await model.keepCurrent() }
        defer { reading.cancel() }
        let idle = try await wait(for: Patience.scaled(.seconds(10)), since: .now) {
            model.floor?.cards.first { $0.id == seatID }?.state == .idle
        }
        try #require(idle, "the joined seat never showed Idle: \(String(describing: model.floor?.cards.map(\.state)))")

        let claim = try await agent.claimNextTask(key: IdempotencyKey())
        let claimStart = ContinuousClock.now
        try #require(try claim.completedResult()?.task.id == task)
        let showsClaim = try await wait(for: Patience.scaled(.seconds(30)), since: claimStart) {
            guard let card = model.floor?.cards.first(where: { $0.id == seatID }) else { return false }
            guard card.state == .working, case .task(let held, _, _, _, _, _)? = card.work else { return false }
            return held.id == task
        }
        let claimElapsed = ContinuousClock.now - claimStart
        try #require(showsClaim, "the claim never reached the floor")
        #expect(claimElapsed <= Self.limit)
        print("Agent floor claim refresh took \(claimElapsed)")

        // The seat now says nothing more, so FR-050's 90-second window closes
        // at its last recorded poll plus 90 seconds, with no committed event.
        let working = try #require(model.floor?.cards.first { $0.id == seatID })
        let lastPoll = try #require(working.seat.lastPolledAt)
        let boundary = lastPoll.addingTimeInterval(90)
        let offset = try await clockOffset(owner)
        let boundaryHere = boundary.addingTimeInterval(offset)
        var earlyStates: Set<FloorState> = []
        let disconnected = try await wait(
            for: .seconds(max(0, boundaryHere.timeIntervalSinceNow)) + Patience.scaled(.seconds(30)), since: .now
        ) {
            guard let floor = model.floor, let card = floor.cards.first(where: { $0.id == seatID }) else { return false }
            if floor.asOf < boundary { earlyStates.insert(card.state) }
            return card.state == .notConnected
        }
        let observed = Date()
        try #require(disconnected, "the seat never showed Not connected after its window closed")
        let boundaryElapsed = observed.timeIntervalSince(boundaryHere)
        let card = try #require(model.floor?.cards.first { $0.id == seatID })
        #expect(earlyStates == [.working], "before the boundary the card showed \(earlyStates)")
        #expect(card.since == boundary)
        #expect(card.seat.lastPolledAt == lastPoll)
        #expect(boundaryElapsed >= -1, "Not connected showed \(-boundaryElapsed) s before the window closed")
        #expect(boundaryElapsed <= 5, "Not connected showed \(boundaryElapsed) s after the window closed")
        print("Agent floor connection boundary refresh took \(String(format: "%.3f", boundaryElapsed)) s "
              + "(clock offset \(String(format: "%.3f", offset)) s)")

        reading.cancel()
        await reading.value
    }

    /// This Mac's clock minus the API's, from one floor read timed on both sides.
    private func clockOffset(_ owner: OwnerClient) async throws -> TimeInterval {
        let before = Date()
        let floor = try await owner.agentFloor(since: before)
        let after = Date()
        let midpoint = before.addingTimeInterval(after.timeIntervalSince(before) / 2)
        return midpoint.timeIntervalSince(floor.asOf)
    }

    private func wait(for duration: Duration, since start: ContinuousClock.Instant, until condition: () -> Bool) async throws -> Bool {
        while !condition() && ContinuousClock.now - start < duration {
            try await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    private struct MissingPrompt: Error {}
}
