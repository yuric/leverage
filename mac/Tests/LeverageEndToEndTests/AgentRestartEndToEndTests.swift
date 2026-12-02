import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@Suite("Automatic restart after a runner error", .enabled(if: handoffEnabled))
struct AgentRestartEndToEndTests {
    @Test("the sweep starts the failed runner three times before Needs you opens")
    func testRestartsThenNeedsYou() async throws {
        try await withHandoffWorld("agent-restart") { world in
            let login = UUID()
            try world.tools.write(scenario: StandInScenario(directives: [
                .reply("claude/run-failed.json", tool: "claude", account: world.accountFolder(login),
                       onPrompt: 1, times: 12),
            ]))
            _ = try await world.addLogin(.claude, name: "Restart login", id: login)
            let agent = try await world.owner.connect("Restart builder", role: .builder, login: login)
            try await world.owner.waitUntilRunning([agent])
            let task = try await world.owner.addReadyTask(
                title: "Agent restart", criteria: ["criterion-1.txt exists."], folder: world.work).task

            var lastRelease = try await Self.waitForError(world, agent: agent, task: task, after: 0)
            for attempt in 1...3 {
                if attempt > 1 { try await Self.makeRestartDue(agent: agent) }
                let previous = lastRelease
                let queued = try await world.follower.wait(
                    for: "automatic start \(attempt)", deadline: attempt == 1 ? 110 : 45
                ) { event in
                    event.type.rawValue == "seat.run_restart_queued" && event.subjectID == agent && event.seq > previous.seq
                }
                if attempt == 1 { #expect(queued.at >= previous.at.addingTimeInterval(60)) }
                let requestID = try #require(queued.id("helper_request_id"))
                #expect(queued.actorKind == .app && queued.commandID == nil)
                #expect(queued.id("seat_id") == agent)
                let request = try await finishedRequest(requestID, owner: world.owner, deadline: 45)
                #expect(request.state == .finished)
                lastRelease = try await Self.waitForError(world, agent: agent, task: task, after: queued.seq)
            }

            let after = lastRelease.seq
            let exhausted = try await world.follower.wait(for: "restart attempts exhausted", deadline: 45) {
                $0.seq > after && $0.type.rawValue == "seat.run_restart_exhausted" && $0.subjectID == agent
            }
            let itemID = try #require(exhausted.id("inbox_item_id"))
            let inbox = try await world.owner.listInbox(afterSeq: nil, wait: nil)
            let items = inbox.items.filter { $0.kind.rawValue == "agent_restart_failed" && $0.aboutID == agent }
            #expect(items.count == 1)
            let item = try #require(items.first)
            #expect(item.id == itemID && item.state == .open)
            #expect(item.choices == [.start, .openAgents, .other])
            #expect(item.solutions?.map(\.choice) == item.choices)
            let releases = await world.follower.events(of: task).filter { $0.type == .taskReleased }
            #expect(releases.count == 12, "the initial run and all three restarts exited on tool failures")
        }
    }

    private static func waitForError(
        _ world: HandoffWorld, agent: UUID, task: UUID, after: Int
    ) async throws -> EventRecord {
        var release: EventRecord?
        for _ in 1...3 {
            let previous = release?.seq ?? after
            release = try await world.follower.wait(for: "runner gave back work", deadline: 45) {
                $0.seq > previous && $0.type == .taskReleased && $0.taskID == task && $0.actorID == agent
            }
        }
        try await eventually("the helper reported the runner error", deadline: Patience.seconds(45)) {
            let seat = try await world.owner.seats().seats.first { $0.id == agent }
            return seat?.runState == .stopped && seat?.runStopReason == .error
        }
        return try #require(release)
    }

    /// Move only this failed runner's deadline. The live sweep makes the
    /// transition the same way it did for the first restart.
    private static func makeRestartDue(agent: UUID) async throws {
        let inherited = ProcessInfo.processInfo.environment
        guard let project = inherited["LEVERAGE_E2E_HANDOFF_PROJECT"],
              project.wholeMatch(of: /leverage-e2e-handoff-[0-9]+-[0-9]+/) != nil else {
            throw EndToEndFailure("the restart test needs the disposable project from scripts/e2e_handoff.sh")
        }
        let command = """
            psql -XAtq -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d leverage_production -c "$1"
            """
        let sql = """
            UPDATE seats SET run_restart_due_at = clock_timestamp()
            WHERE id = '\(agent.contractString)' AND run_state = 'stopped' AND run_stop_reason = 'error'
              AND run_restart_due_at IS NOT NULL RETURNING id;
            """
        let result = try await Subprocess.run(SubprocessRequest(
            executable: "/usr/bin/env",
            arguments: ["docker", "compose", "-f", "compose.yaml", "-f", "compose.test.yaml", "-p", project,
                        "exec", "-T", "db", "sh", "-c", command, "sh", sql],
            environment: Subprocess.environment(
                allowing: ["HOME", "PATH", "TMPDIR", "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CONFIG",
                           "COMPOSE_PROJECT_NAME", "API_IMAGE_TAG", "LEVERAGE_BACKUP_DIR"], from: inherited),
            workingDirectory: EndToEnd.repositoryRoot.path, timeLimit: .seconds(15)))
        let changed = String(decoding: result.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.succeeded && changed == agent.contractString else {
            throw EndToEndFailure("could not make the failed agent's restart due in the disposable database")
        }
    }
}
