import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@Suite("A hosted workspace lock", .enabled(if: ProcessInfo.processInfo.environment["LEVERAGE_HOSTED_E2E"] == "1"))
struct HostedLockEndToEndTests {
    @Test("the reviewer finishes once after its verdict meets an actual hosted workspace lock")
    func hostedWorkspaceUnlocks() async throws {
        let folder = try TestFolder("hosted-lock")
        let work = try folder.folder("work")
        let tools = try StandIns.copy(into: folder.url)
        try tools.write(scenario: StandInScenario(reviews: [.init()], gateFile: "verdict"))
        let owner = try await exchange()
        try await owner.turnShippedRulesOff()
        let helperToken = try #require(await owner.issueHelperToken(
            name: "Hosted lock test", idempotencyKey: IdempotencyKey().value))
        let follower = try await EventFollower.fromNow(owner: owner)
        let helper = try await RunningHelper(token: helperToken, folder: folder, tools: tools)
        let observation = try #require(ProcessInfo.processInfo.environment["LEVERAGE_HOSTED_E2E_OBSERVATION"])

        try await withCleanup {
            let claude = try await owner.addLogin(.claude, name: "Hosted lock builder")
            let codex = try await owner.addLogin(.codex, name: "Hosted lock reviewer")
            let builder = try await owner.connect("Builder", role: .builder, login: claude)
            let reviewer = try await owner.connect("Reviewer", role: .reviewer, login: codex)
            try await owner.waitUntilRunning([builder, reviewer])
            let task = try await owner.addReadyTask(
                title: "Finish a review across a workspace lock", criteria: ["criterion-1.txt exists."], folder: work).task
            _ = try await follower.wait(for: "review.started", deadline: 120) {
                $0.taskID == task && $0.type == .reviewStarted
            }
            try await eventually("the reviewer invokes its stand-in", deadline: 30) {
                try tools.calls().contains { $0.tool == "codex" && $0.argv.contains("exec") && $0.cwd == work.path }
            }

            #expect(try await owner.signOut(key: IdempotencyKey()).outcome == .completed)
            try tools.openGate("verdict")
            try await eventually("the API refuses the verdict while locked", deadline: 30) {
                (try? String(contentsOfFile: observation, encoding: .utf8))?.isEmpty == false
            }
            try #require(String(contentsOfFile: observation, encoding: .utf8) == "423")

            let unlocked = try await exchange()
            let afterLock = EventFollower(owner: unlocked)
            _ = try await afterLock.wait(for: "task.done", deadline: 60) {
                $0.taskID == task && $0.type == .taskDone
            }
            let events = await afterLock.events(of: task)
            #expect(events.filter { $0.type == .reviewStarted }.count == 1)
            #expect(events.filter { $0.type == .reviewPassed }.count == 1)
            #expect(events.filter { $0.type == .taskDone }.count == 1)

            let seats = try await unlocked.seats().seats
            for id in [builder, reviewer] {
                let seat = try #require(seats.first { $0.id == id })
                #expect(seat.runState == .running)
                #expect(seat.runStopReason == nil)
                #expect(seat.restartPending == nil)
            }
        } cleanup: {
            await helper.stop()
        }
    }

    private func exchange() async throws -> OwnerClient {
        // The API test initializer redeems this on the spot. Neither the
        // test nor the API makes an account-service request.
        let transport = HTTPTransport(baseURL: EndToEnd.apiURL, token: "lwg_" + String(repeating: "a", count: 43))
        let result = try await transport.command(
            .exchangeHostedSession, OwnerSessionAnswer.self, key: IdempotencyKey())
        guard case .shown(let session)? = try result.completedResult() else {
            throw EndToEndFailure("hosted exchange returned no device session")
        }
        let owner = OwnerClient(baseURL: EndToEnd.apiURL, sessionToken: session.sessionToken)
        _ = try await owner.ownerIdentity()
        return owner
    }
}
