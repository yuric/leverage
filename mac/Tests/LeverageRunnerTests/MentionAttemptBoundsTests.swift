#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import LeverageKit
import LeverageTestSupport
import Testing
@testable import LeverageRunner

/// Every call of a mention attempt is bounded by the attempt's deadline
/// (FR-128): against a stand-in server that answers 500, never answers, or
/// answers something unreadable at each step, the attempt ends as the
/// server's record says, nothing of it is sent after its deadline, and the
/// next queued item starts by then.
@Suite("Mention attempt deadline")
struct MentionAttemptBoundsTests {
    /// What the stand-in server does to every call of the step under test.
    enum Fault: String, Sendable, CustomTestStringConvertible {
        /// HTTP 500, every time: the runner sends it again.
        case serverError
        /// No answer at all: the request is still in flight at the deadline.
        case hang
        /// The server takes the command, and its answer cannot be read.
        case unreadableTaken
        /// The server does not take it, and its answer cannot be read.
        case unreadableNotTaken
        /// The server takes it, its answer cannot be read, and its record
        /// cannot be read either.
        case unreadableUnconfirmed
        /// The command waits on a check that outlasts the attempt.
        case pending
        /// The API's own `503 service_unavailable`, as it answers while its
        /// release permit has lapsed, before it looks at the command: every
        /// time, or the first time only.
        case permitLapsed
        case permitLapsedOnce
        /// The server does not take it, and its answer cannot be read, the
        /// first time only.
        case unreadableNotTakenOnce
        /// `start_mention` only: every send gets a 500, and the server opens
        /// the attempt at the second, the last its window allows.
        case openedLate
        /// HTTP 500 every time, and the Mac's clock set an hour back after
        /// the first.
        case serverErrorClockBack

        var testDescription: String { rawValue }
        /// A fault of the first call only, which keeps the whole attempt.
        var once: Bool { self == .permitLapsedOnce || self == .unreadableNotTakenOnce }
    }

    enum Step: String, Sendable, CustomTestStringConvertible {
        /// `start_mention`, before there is an attempt; not in the table.
        case start
        case material, createTask, reply, fail
        var testDescription: String { rawValue }
    }

    /// One case: where the fault is, and what the server must end with.
    struct Case: Sendable, CustomTestStringConvertible {
        let step: Step
        let fault: Fault
        /// The attempt's ending on the server once the runner is done:
        /// nil when the deadline is left to end it.
        let ending: StandInServer.Ending?
        /// Whether the reply links the task the request created.
        var linksTask = false
        /// Whether the server holds a task for the request.
        var taskCreated = false

        var testDescription: String { "\(step) \(fault)" }
    }

    static let cases: [Case] = [
        .init(step: .material, fault: .serverError, ending: nil),
        .init(step: .material, fault: .hang, ending: nil),
        .init(step: .material, fault: .unreadableNotTaken, ending: .failed),
        .init(step: .createTask, fault: .serverError, ending: nil),
        .init(step: .createTask, fault: .hang, ending: nil),
        .init(step: .createTask, fault: .pending, ending: .replied, linksTask: true, taskCreated: true),
        .init(step: .createTask, fault: .unreadableTaken, ending: .replied, linksTask: true, taskCreated: true),
        .init(step: .createTask, fault: .unreadableNotTaken, ending: .failed),
        .init(step: .createTask, fault: .unreadableUnconfirmed, ending: nil, taskCreated: true),
        .init(step: .reply, fault: .serverError, ending: nil),
        .init(step: .reply, fault: .hang, ending: nil),
        .init(step: .reply, fault: .unreadableTaken, ending: .replied),
        .init(step: .reply, fault: .unreadableNotTaken, ending: .failed),
        .init(step: .reply, fault: .unreadableUnconfirmed, ending: .replied),
        .init(step: .fail, fault: .serverError, ending: nil),
        .init(step: .fail, fault: .hang, ending: nil),
        .init(step: .fail, fault: .unreadableTaken, ending: .failed),
        .init(step: .material, fault: .permitLapsed, ending: nil),
        .init(step: .createTask, fault: .permitLapsed, ending: nil),
        .init(step: .reply, fault: .permitLapsed, ending: nil),
        .init(step: .fail, fault: .permitLapsed, ending: nil),
        .init(step: .material, fault: .permitLapsedOnce, ending: .replied),
        .init(step: .createTask, fault: .permitLapsedOnce, ending: .replied, linksTask: true, taskCreated: true),
        .init(step: .reply, fault: .permitLapsedOnce, ending: .replied),
        .init(step: .fail, fault: .permitLapsedOnce, ending: .failed),
        .init(step: .fail, fault: .unreadableNotTakenOnce, ending: .failed),
        .init(step: .material, fault: .serverErrorClockBack, ending: nil),
        .init(step: .reply, fault: .serverErrorClockBack, ending: nil),
        .init(step: .fail, fault: .serverErrorClockBack, ending: nil)
    ]

    /// How long is left of the attempt just before the faulty step: at
    /// start for the material, after the tool run for the rest. Shorter
    /// than the pause after an error, so that a pause that crossed the
    /// deadline would show as a send after it. A fault of the first call
    /// only keeps the whole attempt, so that the call sent again can land.
    static let leftAtFault: TimeInterval = 0.5
    /// How late, past its deadline, a send of the attempt may still be
    /// recorded: the time between the runner's check of the clock and the
    /// stand-in's. Not multiplied: its shortness is what is tested.
    static let lateness: TimeInterval = 0.1

    @Test("A step that fails in any way ends the attempt as the server records it, by the deadline",
          arguments: cases)
    func eachStepIsBoundedByTheDeadline(_ given: Case) async throws {
        let clock = ShiftedClock()
        let server = StandInServer(clock: clock, faultyStep: given.step, fault: given.fault,
                                   wantsTask: given.step == .createTask)
        let harness = try Harness()
        server.install(on: harness.api)
        let response: String? = switch given.step {
        case .createTask: Self.proposal
        case .fail: nil
        case .start, .material, .reply: Self.reply
        }
        let driver = AnsweringDriver(response: response) { server.runEnded() }
        let loop = runner(harness, driver: driver, clock: clock)
        // After its second item, the loop waits with nothing to do until the
        // server has the attempt's cost, then stops.
        server.queue([server.mentionID, server.nextMentionID], then: loop)

        #expect(await runToEnd(loop, deadline: .seconds(30)) == 0)

        let attempt = server.attemptID
        let endsAt = try #require(server.endsAtInstant)
        // The server's record.
        #expect(server.ending == given.ending)
        #expect(server.tasks.count == (given.taskCreated ? 1 : 0))
        if given.ending == .replied {
            #expect(server.replyTaskID == (given.linksTask ? server.tasks.first : nil))
        }
        #expect(server.costs == [attempt: server.costKey], "the attempt's cost is reported once, under its own key")
        // Nothing of the attempt was sent after its deadline.
        for call in server.attemptCalls {
            #expect(call.at - endsAt < .seconds(Self.lateness),
                    "\(call.operation.rawValue) was sent \(call.at - endsAt) after the deadline")
        }
        #expect(server.sent(.failMention) == (given.step == .fail || given.ending == .failed),
                "a failure is sent only for what is known not to have posted")
        // The next item started by the deadline.
        let next = try #require(server.nextStartedAt, "the next item was never started")
        #expect(next - endsAt < Patience.scaled(.seconds(1)), "the next item started \(next - endsAt) after the deadline")
    }

    @Test("A cost report that cannot be sent never holds up the attempt's ending, and is sent later under its key",
          arguments: [Fault.serverError, .hang, .unreadableTaken, .permitLapsed], [true, false])
    func costOutage(_ fault: Fault, runFails: Bool) async throws {
        let clock = ShiftedClock()
        let server = StandInServer(clock: clock, faultyStep: nil, fault: fault, wantsTask: false)
        server.costFault = fault
        let harness = try Harness()
        server.install(on: harness.api)
        let driver = AnsweringDriver(response: runFails ? nil : Self.reply) {}
        let loop = runner(harness, driver: driver, clock: clock)
        server.queue([server.mentionID, server.nextMentionID], then: loop)

        #expect(await runToEnd(loop, deadline: .seconds(30)) == 0)

        let attempt = server.attemptID
        #expect(server.ending == (runFails ? .failed : .replied))
        let ended = try #require(server.endedAt)
        let firstCost = try #require(server.firstCostCallAt)
        #expect(ended <= firstCost, "the attempt ended before any cost report was sent")
        let next = try #require(server.nextStartedAt)
        let endsAt = try #require(server.endsAtInstant)
        #expect(next < endsAt, "the next item started while the attempt still had time")
        #expect(server.costs == [attempt: server.costKey], "the late report is taken once, under its own key")
        #expect(server.costTokens == 12)
    }

    @Test("A stop while the cost is being sent still sends it, under its key, within the stop's grace")
    func stopDuringCostSend() async throws {
        let clock = ShiftedClock()
        let server = StandInServer(clock: clock, faultyStep: nil, fault: .hang, wantsTask: false)
        let harness = try Harness()
        server.install(on: harness.api)
        let loop = runner(harness, driver: AnsweringDriver(response: Self.reply) {}, clock: clock)
        // The first cost report gets no answer, and the runner is stopped
        // while it waits for one.
        server.stopAtFirstCost(loop)
        server.queue([server.mentionID], then: loop)

        #expect(await runToEnd(loop, deadline: .seconds(30)) == 0)

        #expect(server.ending == .replied)
        #expect(server.costs == [server.attemptID: server.costKey], "the cost is taken once, under its own key")
        #expect(server.costTokens == 12)
    }

    @Test("A cost report kept when the account stops is sent by the seat's next run, once, under its key")
    func keptCostOutlivesTheRunner() async throws {
        let clock = ShiftedClock()
        let server = StandInServer(clock: clock, faultyStep: nil, fault: .serverError, wantsTask: false)
        server.costFault = .permitLapsed
        let harness = try Harness()
        server.install(on: harness.api)
        let interruption = Interruption(provider: .claude, hasCredential: true, httpRules: { _ in
            [HTTPOutcomeRule(status: 429, errorCodes: ["quota"], outcome: .limit(.perModel),
                             replyFile: "fixture", basis: .invented)]
        })
        let driver = AnsweringDriver(response: nil, limited: true) {}
        let first = runner(harness, driver: driver, clock: clock, interruption: interruption)
        server.queue([server.mentionID], then: first)

        #expect(await runToEnd(first, deadline: .seconds(30)) == RunnerExit.accountStopped.rawValue)
        #expect(first.endReport?.mentionAttemptID == server.attemptID)
        #expect(server.sent(.reportMentionCost), "the cost was sent while the service was out")
        #expect(server.costs.isEmpty, "the outage kept the report")

        // The cost service is back, and the seat's next run starts.
        server.costFault = nil
        let second = runner(harness, driver: driver, clock: clock)
        server.queue([], then: second)

        #expect(await runToEnd(second, deadline: .seconds(30)) == 0)
        #expect(server.costs == [server.attemptID: server.costKey], "the kept report is taken once, under its own key")
        #expect(server.costTokens == 12)
        #expect(await eventually(within: .seconds(5)) { LateMentionCosts.kept(in: Self.costs(harness)).isEmpty },
                "nothing is kept once the server took it")
    }

    @Test("A paid run's cost is kept before its reply, so a seat token that ends before delivery loses no charge")
    func costKeptWhenTheTokenEnds() async throws {
        let clock = ShiftedClock()
        let server = StandInServer(clock: clock, faultyStep: nil, fault: .serverError, wantsTask: false)
        server.replyUnauthenticated = true
        let harness = try Harness()
        server.install(on: harness.api)
        let driver = AnsweringDriver(response: Self.reply) {}
        let first = runner(harness, driver: driver, clock: clock)
        server.queue([server.mentionID], then: first)

        #expect(await runToEnd(first, deadline: .seconds(30)) == RunnerExit.unauthenticated.rawValue)
        #expect(server.costs.isEmpty, "the run ended before its cost was sent")

        // The helper starts the seat again with its new token.
        server.replyUnauthenticated = false
        let second = runner(harness, driver: driver, clock: clock)
        server.queue([], then: second)

        #expect(await runToEnd(second, deadline: .seconds(30)) == 0)
        #expect(server.costs == [server.attemptID: server.costKey], "the kept report is taken once, under its own key")
        #expect(server.costTokens == 12)
        #expect(await eventually(within: .seconds(5)) { LateMentionCosts.kept(in: Self.costs(harness)).isEmpty })
    }

    @Test("A kept cost report the server keeps failing holds back no other")
    func oneFailingReportHoldsBackNoOther() async throws {
        let harness = try Harness()
        let folder = Self.costs(harness)
        let stuck = Self.report(UUID(uuidString: "00000000-0000-4000-8000-000000000001")!)
        let next = Self.report(UUID(uuidString: "ffffffff-ffff-4fff-bfff-ffffffffffff")!)
        try LateMentionCosts.store(stuck, in: folder)
        try LateMentionCosts.store(next, in: folder)
        #expect(LateMentionCosts.kept(in: folder).map(\.key) == [stuck.key, next.key], "the failing one is tried first")
        let taken = Counter()
        harness.api.script {
            $0.reportMentionCost = { _, _, key in
                if key == stuck.key { throw LeverageClientError.unexpectedStatus(500) }
                taken.increment()
                return .completed(nil, key: key.value, command: .reportMentionCost)
            }
        }
        let costs = LateMentionCosts(folder: folder)
        costs.resume(context: Self.context(harness))
        #expect(await eventually(within: .seconds(10)) { taken.value == 1 }, "the second charge lands")
        #expect(await eventually(within: .seconds(5)) { LateMentionCosts.kept(in: folder).map(\.key) == [stuck.key] },
                "the first stays kept, still pending")
        costs.stop()
    }

    @Test("A kept cost report belongs to its seat: a run of another seat or workspace never sends or removes it")
    func keptCostOfAnotherWorkspace() async throws {
        let harness = try Harness()
        let support = harness.folder.path("support").path
        let mine = LateMentionCosts.folder(supportFolder: support, seatID: UUID())
        let report = Self.report(UUID())
        try LateMentionCosts.store(report, in: mine)
        let sent = Counter()
        harness.api.script {
            $0.reportMentionCost = { _, _, _ in
                sent.increment()
                throw TransportError(code: .notFound, message: "No such mention")
            }
        }
        // A seat of another workspace in the same support folder.
        let other = LateMentionCosts(folder: LateMentionCosts.folder(supportFolder: support, seatID: UUID()))
        other.resume(context: Self.context(harness))
        try await Task.sleep(for: .milliseconds(200))
        other.stop()
        #expect(sent.value == 0, "another seat's run does not send it")
        #expect(LateMentionCosts.kept(in: mine).map(\.key) == [report.key], "and does not remove it")

        // The seat's own run, later, sends it.
        harness.api.script {
            $0.reportMentionCost = { _, _, key in .completed(nil, key: key.value, command: .reportMentionCost) }
        }
        let own = LateMentionCosts(folder: mine)
        own.resume(context: Self.context(harness))
        #expect(await eventually(within: .seconds(5)) { LateMentionCosts.kept(in: mine).isEmpty })
        own.stop()
    }

    @Test("An attempt the server opened at the last start of its window, whose answer was lost, is picked up at once")
    func startOpenedOnItsLastRetry() async throws {
        let clock = ShiftedClock()
        let server = StandInServer(clock: clock, faultyStep: .start, fault: .openedLate, wantsTask: false)
        let harness = try Harness()
        server.install(on: harness.api)
        let window: Duration = .milliseconds(1500)
        let loop = runner(harness, driver: AnsweringDriver(response: Self.reply) {}, clock: clock, startWindow: window)
        server.queue([server.mentionID], then: loop)

        #expect(await runToEnd(loop, deadline: .seconds(30)) == 0)

        #expect(server.startKeys.count == 1, "every start was sent under one key")
        let first = try #require(server.startCalls.first)
        // The window here is also the most the runner gives an attempt, too short for a run:
        // it learns the attempt and ends it at once, as failed.
        #expect(server.ending == .failed, "the seat took up the attempt it had opened and ended it")
        let ended = try #require(server.endedAt)
        #expect(ended - first < window + Patience.scaled(.seconds(2)),
                "it ended \(ended - first) after the first start, not at its ten-minute deadline")
        #expect(server.costs == [server.attemptID: server.costKey])
    }

    @Test("A clock set back after the server opened the attempt, before its answer arrived, does not lengthen the attempt")
    func clockSetBackBeforeTheStartAnswer() async throws {
        let clock = ShiftedClock()
        let server = StandInServer(clock: clock, faultyStep: .reply, fault: .serverError, wantsTask: false)
        server.clockBackAtStart = true
        let harness = try Harness()
        server.install(on: harness.api)
        let driver = AnsweringDriver(response: Self.reply) { server.runEnded() }
        let loop = runner(harness, driver: driver, clock: clock)
        server.queue([server.mentionID, server.nextMentionID], then: loop)

        #expect(await runToEnd(loop, deadline: .seconds(30)) == 0)

        let endsAt = try #require(server.endsAtInstant)
        #expect(server.ending == nil, "the deadline ends it")
        for call in server.attemptCalls {
            #expect(call.at - endsAt < .seconds(Self.lateness),
                    "\(call.operation.rawValue) was sent \(call.at - endsAt) after the deadline")
        }
        let next = try #require(server.nextStartedAt, "the next item was never started")
        #expect(next - endsAt < Patience.scaled(.seconds(1)), "the next item started \(next - endsAt) after the deadline")
    }

    @Test("A start whose answer is lost after the server opened the attempt is sent again under its key only for its window, and the seat goes on")
    func lostStartResponse() async throws {
        let clock = ShiftedClock()
        let server = StandInServer(clock: clock, faultyStep: .start, fault: .serverError, wantsTask: false)
        let harness = try Harness()
        server.install(on: harness.api)
        let window: Duration = .milliseconds(1500)
        let loop = runner(harness, driver: AnsweringDriver(response: Self.reply) {}, clock: clock, startWindow: window)
        server.queue([server.mentionID, server.nextMentionID], then: loop, until: { server.nextStartedAt != nil })

        #expect(await runToEnd(loop, deadline: .seconds(30)) == 0)

        #expect(server.endsAt != nil, "the server opened the attempt at the first send")
        let starts = server.startCalls
        #expect(starts.count >= 2, "the start was sent again")
        #expect(server.startKeys.count == 1, "under the key of its first send")
        let first = try #require(starts.first)
        let next = try #require(server.nextStartedAt, "the seat never reached its next item")
        #expect(next - first < window + Patience.scaled(.seconds(1)), "the next item started \(next - first) after the first send")
    }

    private static func costs(_ harness: Harness) -> URL {
        LateMentionCosts.folder(supportFolder: harness.folder.path("support").path, seatID: seatID)
    }

    private static func report(_ attempt: UUID) -> LateMentionCosts.Report {
        LateMentionCosts.Report(mentionID: UUID(), key: IdempotencyKey("mention-cost-\(attempt.contractString)")!,
                                request: MentionCostRequest(attemptID: attempt, tokens: 3, spend: 0.5))
    }

    private static func context(_ harness: Harness) -> FlowContext {
        FlowContext(api: harness.api, driver: ScriptedDriver.agreeable(), timing: .fast(),
            log: Log(component: "mention-bounds-test", write: { _ in }), state: RunnerState(),
            workRoot: harness.workRoot, home: harness.folder.url.path, supportFolder: harness.folder.path("support").path,
            interruption: Interruption(provider: .claude, hasCredential: false))
    }

    /// The seat every runner of these tests runs for.
    private static let seatID = UUID()

    @Test("A request to a server that never answers is cancelled at the deadline, with the transport's own timeout and retries")
    func realTransportStopsAtTheDeadline() async throws {
        let server = try SilentServer()
        let api = AgentClient(baseURL: server.url, seatToken: "lvs_made-up-seat-secret")
        let harness = try Harness()
        let context = FlowContext(api: api, driver: ScriptedDriver.agreeable(), timing: .fast(),
            log: Log(component: "mention-bounds-test", write: { _ in }), state: RunnerState(),
            workRoot: harness.workRoot, home: harness.folder.url.path, supportFolder: harness.folder.path("support").path,
            interruption: Interruption(provider: .claude, hasCredential: false))
        // The transport alone would wait 30 seconds, three times.
        let left: Duration = .milliseconds(500)
        let started = ContinuousClock.now
        let deadline = started + left
        let sent = try await context.command("fail_mention", key: IdempotencyKey("mention-fail-silent")!, by: deadline) {
            try await api.failMention(mentionID: UUID(), MentionFailRequest(attemptID: UUID()), key: $0)
        }
        let waited = ContinuousClock.now - started
        guard case .expired = sent else {
            Issue.record("a request with no answer came to \(sent), not expired")
            return
        }
        #expect(waited >= left, "it waited for the server until the deadline")
        #expect(waited < left + Patience.scaled(.seconds(2)), "it waited \(waited) for a deadline \(left) away")
        #expect(server.connections() >= 1, "the request reached the server")
    }

    // MARK: - The runner

    private static let reply = #"{"text":"Reply.","mentions":[{"alias":"owner"}]}"#
    private static let proposal =
        #"{"text":"Reply.","proposal":{"title":"Report","details":"Prepare the agenda.","criteria":[{"text":"Agenda is prepared","kind":"build"},{"text":"An independent reviewer agrees","kind":"review"}]}}"#

    private func runner(_ harness: Harness, driver: any ToolDriver, clock: ShiftedClock,
                        interruption: Interruption? = nil, startWindow: Duration? = nil) -> RunnerLoop {
        let descriptor = HarnessDescriptor(harness: .claudeCode, displayName: "Stand-in", runtime: .cliTool,
            acceptedLogins: [.claude], acceptedTokenWireFamilies: [], canReview: true, canAct: false,
            canRunCommands: false, canDisableFileAndShellTools: true, tool: nil)
        // A pause after an error longer than what is left at the fault.
        var timing = RunnerTiming(nextWait: 0, errorPause: .seconds(1), idlePause: .milliseconds(5),
                                  heartbeatInterval: { _, _ in .seconds(3600) })
        timing.now = { clock.now() }
        timing.instant = { clock.instant() }
        timing.lateReportWindow = .milliseconds(200)
        if let startWindow { timing.mentionAttemptLength = startWindow }
        return RunnerLoop(role: .builder, api: harness.api, driver: driver, workRoot: harness.workRoot,
            home: harness.folder.url.path, supportFolder: harness.folder.path("support").path, timing: timing,
            interruption: interruption, seatID: Self.seatID, providerTables: ProviderTables(providers: [Provider.claude.descriptor], harnesses: [descriptor]),
            isolatedRoot: harness.isolatedRoot, log: Log(component: "mention-bounds-test", write: { _ in }))
    }

    /// Answers with `response` framed as the prompt asks, or fails when it
    /// is nil; calls `after` once the run is over.
    private struct AnsweringDriver: IsolatedToolDriver {
        let response: String?
        /// The run meets a provider limit, which stops the account.
        var limited = false
        let after: @Sendable () -> Void

        func execute(_ request: ToolRunRequest) async throws -> ToolRun {
            Issue.record("Mention invoked the ordinary tool")
            return .failed(.reportedError, nil)
        }

        func executeIsolated(_ request: ToolRunRequest) async throws -> ToolRun {
            defer { after() }
            if limited {
                return .failed(.reportedError, .http(.init(status: 429, headers: [:], allowedHeaders: [],
                                                           errorCode: "quota", errorType: nil)))
            }
            guard let response else { return .failed(.reportedError, nil) }
            let match = try #require(request.prompt.firstMatch(of: /LEVERAGE-MENTION-([0-9a-f]{12})-BEGIN/))
            let nonce = String(match.output.1)
            let text = "LEVERAGE-MENTION-\(nonce)-BEGIN\n\(response)\nLEVERAGE-MENTION-\(nonce)-END"
            return .answered(ToolAnswer(text: text, usage: .none, spend: 0.25))
        }

        func spent(by run: ToolRun) -> RunSpent { .init(tokens: 12, spend: 0.25) }
    }
}

/// A loopback server that takes connections and never answers: the kernel
/// completes each connection in its backlog, so a request is sent and waits
/// for its answer.
final class SilentServer: @unchecked Sendable {
    let url: URL
    private let descriptor: Int32

    init() throws {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(fd, socketAddress, length) == 0 && getsockname(fd, socketAddress, &length) == 0
            }
        }
        guard bound, listen(fd, 16) == 0 else {
            close(fd)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        descriptor = fd
        url = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))")!
    }

    deinit { close(descriptor) }

    /// Connections waiting in the backlog, taken now; none is answered.
    func connections() -> Int {
        var count = 0
        let flags = fcntl(descriptor, F_GETFL)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
        while true {
            let accepted = accept(descriptor, nil, nil)
            guard accepted >= 0 else { return count }
            close(accepted)
            count += 1
        }
    }
}

/// The runner's wall and monotonic clocks, which a test moves forward
/// together, as if that time had passed, so that an attempt can reach its
/// deadline within a second; and the wall clock alone, as when the Mac's
/// clock is set. The runner's sleeps stay real.
final class ShiftedClock: @unchecked Sendable {
    private let lock = NSLock()
    /// Time that has passed, on both clocks.
    private var passed: TimeInterval = 0
    /// How far the wall clock alone was set.
    private var wallSet: TimeInterval = 0

    func now() -> Date { lock.withLock { Date().addingTimeInterval(passed + wallSet) } }
    func instant() -> ContinuousClock.Instant { lock.withLock { ContinuousClock.now + .seconds(passed) } }

    /// Lets time pass until `date` is `left` seconds away.
    func set(_ date: Date, secondsAway left: TimeInterval) {
        lock.withLock { passed = date.timeIntervalSince(Date()) - wallSet - left }
    }

    /// Lets time pass, on both clocks, until `instant` is `left` seconds away.
    func pass(until instant: ContinuousClock.Instant, secondsAway left: TimeInterval) {
        lock.withLock { passed += (instant - (ContinuousClock.now + .seconds(passed))).timeInterval - left }
    }

    /// Sets the wall clock alone `seconds` forward, or back.
    func setWall(by seconds: TimeInterval) {
        lock.withLock { wallSet += seconds }
    }
}

/// The server's side of one mention attempt, as the API keeps it: commands
/// recorded under their keys, an attempt that is open until it ends or its
/// deadline passes, and one cost report per attempt.
final class StandInServer: @unchecked Sendable {
    enum Ending: Equatable, Sendable { case replied, failed }

    struct Call: Sendable {
        let operation: ContractOperation
        /// On the monotonic clock, which setting the wall clock leaves alone.
        let at: ContinuousClock.Instant
    }

    let mentionID = UUID()
    let nextMentionID = UUID()
    let attemptID = UUID()
    var costKey: String { "mention-cost-\(attemptID.contractString)" }

    private let clock: ShiftedClock
    private let faultyStep: MentionAttemptBoundsTests.Step?
    private let fault: MentionAttemptBoundsTests.Fault
    private let wantsTask: Bool
    private let lock = NSLock()
    private var state = State()
    var costFault: MentionAttemptBoundsTests.Fault? {
        get { lock.withLock { state.costFault } }
        set { lock.withLock { state.costFault = newValue } }
    }
    var replyUnauthenticated: Bool {
        get { lock.withLock { state.replyUnauthenticated } }
        set { lock.withLock { state.replyUnauthenticated = newValue } }
    }
    var clockBackAtStart: Bool {
        get { lock.withLock { state.clockBackAtStart } }
        set { lock.withLock { state.clockBackAtStart = newValue } }
    }

    private struct State {
        var endsAt: Date?
        /// The deadline as the server keeps it, on the monotonic clock.
        var endsAtInstant: ContinuousClock.Instant?
        /// Calls of the faulty step so far.
        var faultyCalls = 0
        var ending: Ending?
        var endedAt: ContinuousClock.Instant?
        var replyTaskID: UUID?
        var tasks: [UUID] = []
        var receipts: [String: PlainOutcome] = [:]
        var costs: [UUID: String] = [:]
        var costTokens: Int?
        var calls: [Call] = []
        var nextStartedAt: ContinuousClock.Instant?
        var firstCostCallAt: ContinuousClock.Instant?
        var costFault: MentionAttemptBoundsTests.Fault?
        /// Stopped, with no answer, at the first cost report.
        var stopAtCost: RunnerLoop?
        /// The keys `start_mention` was sent under, for the first mention.
        var startKeys: Set<String> = []
        /// `reply_to_mention` answers 401: the seat's token was replaced.
        var replyUnauthenticated = false
        /// The Mac's clock is set an hour back once the attempt is open,
        /// before the start's answer reaches the runner.
        var clockBackAtStart = false
    }

    init(clock: ShiftedClock, faultyStep: MentionAttemptBoundsTests.Step?, fault: MentionAttemptBoundsTests.Fault,
         wantsTask: Bool) {
        self.clock = clock
        self.faultyStep = faultyStep
        self.fault = fault
        self.wantsTask = wantsTask
    }

    var endsAt: Date? { lock.withLock { state.endsAt } }
    var endsAtInstant: ContinuousClock.Instant? { lock.withLock { state.endsAtInstant } }
    var ending: Ending? { lock.withLock { state.ending } }
    var endedAt: ContinuousClock.Instant? { lock.withLock { state.endedAt } }
    var replyTaskID: UUID? { lock.withLock { state.replyTaskID } }
    var tasks: [UUID] { lock.withLock { state.tasks } }
    var costs: [UUID: String] { lock.withLock { state.costs } }
    var costTokens: Int? { lock.withLock { state.costTokens } }
    var nextStartedAt: ContinuousClock.Instant? { lock.withLock { state.nextStartedAt } }
    var firstCostCallAt: ContinuousClock.Instant? { lock.withLock { state.firstCostCallAt } }
    /// The calls of the attempt that its deadline bounds; a late cost report is not one.
    var startKeys: Set<String> { lock.withLock { state.startKeys } }
    /// When `start_mention` was sent for the first mention.
    var startCalls: [ContinuousClock.Instant] {
        lock.withLock { state.calls.filter { $0.operation == .startMention }.map(\.at) }
    }
    var attemptCalls: [Call] { lock.withLock { state.calls.filter { $0.operation != .reportMentionCost } } }
    func sent(_ operation: ContractOperation) -> Bool { lock.withLock { state.calls.contains { $0.operation == operation } } }

    /// The tool run is over: a fault after it is reached with
    /// `leftAtFault` of the attempt left.
    func runEnded() {
        guard faultyStep != .material, faultyStep != .start, faultyStep != nil, !fault.once,
              let endsAt = endsAtInstant else { return }
        clock.pass(until: endsAt, secondsAway: MentionAttemptBoundsTests.leftAtFault)
    }

    /// Stops `loop` at the first cost report, which then gets no answer.
    func stopAtFirstCost(_ loop: RunnerLoop) {
        lock.withLock { state.stopAtCost = loop }
    }

    /// The next items, then nothing until the server has the attempt's
    /// cost, then a stop.
    func queue(_ mentions: [UUID], then loop: RunnerLoop, until done: (@Sendable () -> Bool)? = nil) {
        let items = Queue(mentions.map { NextItem(kind: .mention, id: $0.contractString) }) { [self] in
            if !(done?() ?? !costs.isEmpty) { return NextItem(kind: .none) }
            loop.stop()
            return NextItem(kind: .none)
        }
        lock.withLock { pendingQueue = items }
    }

    private var pendingQueue: Queue<NextItem>?

    func install(on api: FakeAgentAPI) {
        api.script { [self] in
            $0.next = { _ in
                try await Task.sleep(for: .milliseconds(1))
                return try #require(self.lock.withLock { self.pendingQueue }).next()
            }
            $0.startMention = { mention, key in
                let now = self.clock.now()
                let instant = self.clock.instant()
                if mention == self.nextMentionID {
                    self.lock.withLock { self.state.nextStartedAt = self.state.nextStartedAt ?? instant }
                    return .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value,
                                    command: .startMention)
                }
                // A start the server took at its first send, whose answers
                // are all lost: every send, that one included, gets a 500.
                if self.faultyStep == .start {
                    self.lock.withLock {
                        self.state.calls.append(Call(operation: .startMention, at: instant))
                        self.state.startKeys.insert(key.value)
                        let sends = self.state.calls.filter { $0.operation == .startMention }.count
                        guard self.state.endsAt == nil else { return }
                        if self.fault == .openedLate {
                            // The last send its window allows; ten seconds for the margin.
                            guard sends == 2 else { return }
                            let endsAt = now.addingTimeInterval(13)
                            self.state.endsAt = endsAt
                            self.state.endsAtInstant = instant + .seconds(13)
                            self.state.receipts[key.value] = .completed(.object([
                                "attempt_id": .string(self.attemptID.contractString),
                                "ends_at": .string(LeverageJSON.string(from: endsAt))
                            ]), key: key.value, command: .startMention)
                        } else {
                            self.state.endsAt = now.addingTimeInterval(600)
                            self.state.endsAtInstant = instant + .seconds(600)
                        }
                    }
                    throw LeverageClientError.unexpectedStatus(500)
                }
                // Ten seconds for the runner's margin, one for the tool, and
                // the pause before a call sent again.
                let endsAt = now.addingTimeInterval(13)
                self.lock.withLock {
                    self.state.endsAt = endsAt
                    self.state.endsAtInstant = instant + .seconds(13)
                }
                if self.clockBackAtStart { self.clock.setWall(by: -3600) }
                if self.faultyStep == .material, !self.fault.once {
                    self.clock.set(endsAt, secondsAway: MentionAttemptBoundsTests.leftAtFault)
                }
                return .completed(MentionStartResult(attemptID: self.attemptID, endsAt: endsAt), key: key.value,
                                  command: .startMention)
            }
            $0.mention = { _, attempt in
                try await self.answer(.material, .getMention) {
                    // A request the server has used names its task instead.
                    let task = self.lock.withLock { self.state.tasks.first }
                    return MentionMaterial(kind: .chat, attemptID: attempt, aliases: [.owner],
                        taskRequest: self.wantsTask && task == nil ? NewTaskRequest(projectID: nil) : nil,
                        openingMessage: .init(id: UUID(), authorKind: .owner, authorName: "Owner", text: "Plan it."),
                        previous: [], requestedTaskID: task)
                }
            }
            $0.createTask = { _, key in
                try await self.command(.createTask, .createTask, key: key, command: .addTask) { open in
                    guard open else { return (.refused, nil) }
                    let task = UUID()
                    self.state.tasks.append(task)
                    return (.completed, .object(["task_id": .string(task.contractString), "state": .string("ready")]))
                } typed: { result in
                    guard case .object(let fields)? = result, case .string(let id)? = fields["task_id"],
                          let task = UUID(uuidString: id) else { return nil }
                    return AgentTaskCreated(taskID: task, state: .ready)
                }
            }
            $0.replyToMention = { _, request, key in
                if self.replyUnauthenticated { throw TransportError(code: .unauthenticated, message: "Unauthorized") }
                return try await self.command(.reply, .replyToMention, key: key, command: .replyToMention) { open in
                    guard open else { return (.refused, nil) }
                    self.end(.replied)
                    self.state.replyTaskID = request.newTaskID
                    return (.completed, .object(["reply_id": .string(UUID().contractString), "outcomes": .array([])]))
                } typed: { _ in MentionReplyResult(replyID: UUID(), outcomes: []) }
            }
            $0.failMention = { _, _, key in
                try await self.command(.fail, .failMention, key: key, command: .failMention) { open in
                    guard open else { return (.refused, nil) }
                    self.end(.failed)
                    return (.completed, nil)
                } typed: { $0 }
            }
            $0.reportMentionCost = { _, request, key in
                try await self.cost(request, key: key)
            }
            $0.command = { key in
                let now = self.clock.instant()
                self.lock.withLock { self.state.calls.append(Call(operation: .getCommand, at: now)) }
                if self.fault == .unreadableUnconfirmed, self.faultyStep != nil {
                    throw LeverageClientError.unexpectedStatus(500)
                }
                guard let receipt = self.lock.withLock({ self.state.receipts[key.value] }) else {
                    throw TransportError(code: .notFound, message: "No such command")
                }
                return receipt
            }
        }
    }

    // MARK: - Answers

    private enum Kind { case completed, refused, pending }

    /// Records the call with its time; whether the fault applies to it:
    /// its step is the faulty one and, for a fault of the first call only,
    /// it is that call. The clock fault sets the wall clock an hour back
    /// after the first call.
    private func arrive(_ step: MentionAttemptBoundsTests.Step, _ operation: ContractOperation) -> Bool {
        let now = clock.instant()
        let calls = lock.withLock { () -> Int in
            state.calls.append(Call(operation: operation, at: now))
            guard step == faultyStep else { return 0 }
            state.faultyCalls += 1
            return state.faultyCalls
        }
        guard calls > 0 else { return false }
        if fault == .serverErrorClockBack, calls == 1 { clock.setWall(by: -3600) }
        return !fault.once || calls == 1
    }

    /// The API's answer while its release permit has lapsed, as
    /// `AgentClient` reads its body
    /// (`{"error":{"code":"service_unavailable","message":"Service Unavailable"}}`).
    static let permitLapsed = TransportError(code: .serviceUnavailable, message: "Service Unavailable")

    private func answer<Value>(_ step: MentionAttemptBoundsTests.Step, _ operation: ContractOperation,
                               _ value: () throws -> Value) async throws -> Value {
        if arrive(step, operation) {
            switch fault {
            case .serverError, .serverErrorClockBack, .openedLate: throw LeverageClientError.unexpectedStatus(500)
            case .permitLapsed, .permitLapsedOnce: throw Self.permitLapsed
            case .hang: try await hang()
            case .unreadableTaken, .unreadableNotTaken, .unreadableNotTakenOnce, .unreadableUnconfirmed, .pending:
                throw LeverageClientError.invalidBody
            }
        }
        return try value()
    }

    private func open(at now: ContinuousClock.Instant) -> Bool {
        state.ending == nil && state.endsAtInstant.map { now < $0 } == true
    }

    private func end(_ ending: Ending) {
        state.ending = ending
        state.endedAt = clock.instant()
    }

    /// A command as the API runs it: a repeated key returns its first
    /// outcome; otherwise `perform` decides, while the attempt is open.
    private func command<Result: Sendable>(
        _ step: MentionAttemptBoundsTests.Step, _ operation: ContractOperation, key: IdempotencyKey,
        command name: CommandName, perform: @escaping (Bool) -> (Kind, JSONValue?),
        typed: @escaping (JSONValue?) -> Result?
    ) async throws -> CommandOutcome<Result> {
        let faulty = arrive(step, operation)
        if faulty {
            switch fault {
            case .serverError, .serverErrorClockBack, .openedLate: throw LeverageClientError.unexpectedStatus(500)
            case .permitLapsed, .permitLapsedOnce: throw Self.permitLapsed
            case .hang: try await hang()
            case .unreadableNotTaken, .unreadableNotTakenOnce: throw LeverageClientError.invalidBody
            case .unreadableTaken, .unreadableUnconfirmed:
                _ = record(key, name, perform)
                throw LeverageClientError.invalidBody
            case .pending:
                lock.withLock {
                    if state.receipts[key.value] == nil {
                        _ = perform(open(at: clock.instant()))
                        state.receipts[key.value] = .pending(key: key.value, command: name)
                    }
                }
                return .pending(key: key.value, command: name)
            }
        }
        let receipt = record(key, name, perform)
        switch receipt.outcome {
        case .completed: return .completed(typed(receipt.result), key: key.value, command: name)
        case .pending: return .pending(key: key.value, command: name)
        case .refused:
            return .refused(receipt.refusal ?? Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value,
                            command: name)
        }
    }

    private func record(_ key: IdempotencyKey, _ name: CommandName, _ perform: (Bool) -> (Kind, JSONValue?))
        -> PlainOutcome {
        lock.withLock {
            if let first = state.receipts[key.value] { return first }
            let (kind, result) = perform(open(at: clock.instant()))
            let outcome: PlainOutcome = switch kind {
            case .completed: .completed(result, key: key.value, command: name)
            case .pending: .pending(key: key.value, command: name)
            case .refused: .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value, command: name)
            }
            state.receipts[key.value] = outcome
            return outcome
        }
    }

    private func cost(_ request: MentionCostRequest, key: IdempotencyKey) async throws -> PlainOutcome {
        let now = clock.instant()
        let stopping = lock.withLock { () -> RunnerLoop? in
            defer { state.stopAtCost = nil }
            return state.stopAtCost
        }
        if let stopping {
            lock.withLock { state.calls.append(Call(operation: .reportMentionCost, at: now)) }
            stopping.stop()
            try await hang()
        }
        let fault = lock.withLock { () -> MentionAttemptBoundsTests.Fault? in
            state.calls.append(Call(operation: .reportMentionCost, at: now))
            state.firstCostCallAt = state.firstCostCallAt ?? now
            // The cost service comes back once the next item has started.
            return state.nextStartedAt == nil ? state.costFault : nil
        }
        let take = { () -> PlainOutcome in
            self.lock.withLock {
                if let first = self.state.receipts[key.value] { return first }
                let outcome: PlainOutcome
                if self.state.costs[request.attemptID] == nil {
                    self.state.costs[request.attemptID] = key.value
                    self.state.costTokens = request.tokens
                    outcome = .completed(nil, key: key.value, command: .reportMentionCost)
                } else {
                    outcome = .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value,
                                       command: .reportMentionCost)
                }
                self.state.receipts[key.value] = outcome
                return outcome
            }
        }
        switch fault {
        case .serverError?: throw LeverageClientError.unexpectedStatus(500)
        case .permitLapsed?: throw Self.permitLapsed
        case .hang?: try await hang()
        case .unreadableTaken?:
            _ = take()
            throw LeverageClientError.invalidBody
        default: return take()
        }
    }

    /// Never answers; a cancelled request ends.
    private func hang() async throws -> Never {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}
