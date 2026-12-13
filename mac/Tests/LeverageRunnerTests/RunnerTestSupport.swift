import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

// What the runner's tests share: made-up contract values, a queue of
// answers, a tool driver that follows a script, and a way to run the loop
// to its end under a deadline.

enum Fixture {
    static let seatID = UUID(uuidString: "00000000-0000-4000-8000-0000000000a1")!

    static func criterion(
        _ taskID: UUID, _ position: Int, _ text: String, kind: CriterionKind = .build,
        state: CriterionState = .open, id: UUID = UUID()
    ) -> Criterion {
        Criterion(id: id, taskID: taskID, position: position, text: text, kind: kind, state: state)
    }

    static func briefing(
        hash: String, criteria: [Criterion], roleFile: String = "You build what the contract asks.",
        tags: [BriefingTag] = [], previousRuns: [TaskRun] = []
    ) -> Briefing {
        Briefing(
            hash: hash,
            versions: BriefingVersions(roleFileVersion: "0.0.0", contractVersion: 1),
            roleFile: roleFile,
            contract: BriefingContract(
                contractVersion: 1, title: "Update the pricing page",
                details: "Use the figures in the price list.", criteria: criteria), tags: tags,
            previousRuns: previousRuns)
    }

    static func task(_ id: UUID, workReference: String?) -> TaskSummary {
        TaskSummary(id: id, title: "Update the pricing page",
                    state: .working, holderSeatID: seatID, builderSeatID: seatID, workReference: workReference)
    }

    static func claim(
        _ taskID: UUID, criteria: [Criterion], workReference: String?, hash: String = "hash-0",
        tags: [BriefingTag] = [], previousRuns: [TaskRun] = [], subagentsEnabled: Bool? = nil
    ) -> TaskClaim {
        TaskClaim(
            task: task(taskID, workReference: workReference),
            lease: Lease(seatID: seatID, leaseDueAt: Date().addingTimeInterval(3600)),
            briefing: briefing(hash: hash, criteria: criteria, tags: tags, previousRuns: previousRuns),
            workReference: workReference,
            credentialID: UUID(), model: nil, subagentsEnabled: subagentsEnabled)
    }

    static func reviewClaim(
        _ reviewID: UUID, taskID: UUID, criteria: [Criterion], workReference: String?, hash: String = "review-0",
        subagentsEnabled: Bool? = nil
    ) -> ReviewClaim {
        ReviewClaim(
            review: Review(id: reviewID, taskID: taskID, round: 0, reviewerSeatID: seatID),
            lease: Lease(seatID: seatID, leaseDueAt: Date().addingTimeInterval(3600)),
            briefing: briefing(hash: hash, criteria: criteria, roleFile: "You review the work."),
            workReference: workReference, credentialID: UUID(), model: nil, subagentsEnabled: subagentsEnabled)
    }

    static func done(_ command: CommandName) -> PlainOutcome {
        .completed(.object([:]), key: "k", command: command)
    }

    static func refused(_ code: RefusalCode, _ command: CommandName) -> PlainOutcome {
        .refused(Refusal(code: code, ruleID: nil, reason: nil), key: "k", command: command)
    }

    static func beat() -> CommandOutcome<HeartbeatResult> {
        .completed(HeartbeatResult(leaseDueAt: Date().addingTimeInterval(3600)), key: "k", command: .heartbeat)
    }
}

/// Answers handed out in order; once they are used up, `then` answers.
final class Queue<Item: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Item]
    private let then: @Sendable () -> Item

    init(_ items: [Item], then: @escaping @Sendable () -> Item) {
        self.items = items
        self.then = then
    }

    func next() -> Item {
        let item: Item? = lock.withLock { items.isEmpty ? nil : items.removeFirst() }
        return item ?? then()
    }
}

/// A counter several tasks may touch.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    @discardableResult
    func increment() -> Int { lock.withLock { count += 1; return count } }
    var value: Int { lock.withLock { count } }
}

/// A tool driver that follows a script instead of running a tool.
final class ScriptedDriver: ToolDriver, @unchecked Sendable {
    enum Step: Sendable {
        case answer(String, tokens: Int)
        /// An answer of a run on an API token, with its priced spend.
        case answerSpending(String, tokens: Int, spend: Decimal)
        case fail(ToolFailure)
        /// A failed run whose outputs a detector reads.
        case failRun(ToolFailure, ToolRunRecord)
        /// Runs until it is cancelled, as a long tool run does.
        case block
    }

    struct Run: Sendable {
        let prompt: String
        let folder: URL
        let purpose: ToolPurpose
        /// The run's own time limit, if the caller set one.
        let timeLimitSeconds: Int?
        let seatModel: Bool
        /// The folders outside its own the run may read (FR-201).
        var readableFolders: [URL] = []
        /// What the subagents switch said about the run (FR-219).
        var subagents: SubagentPermission = .asBefore
    }

    private let lock = NSLock()
    private var recorded: [Run] = []
    private var cancelled = 0
    private let respond: @Sendable (ToolRunRequest) async -> Step
    /// The translation that reads a failed run's output for its transcript;
    /// with none, a failed run's output reads as nothing.
    var reader: (any HarnessTranslation)?

    init(_ respond: @escaping @Sendable (String, ToolPurpose) -> Step) {
        self.respond = { respond($0.prompt, $0.purpose) }
    }

    /// A driver that sees the whole request, and may take its time.
    init(request respond: @escaping @Sendable (ToolRunRequest) async -> Step) {
        self.respond = respond
    }

    /// Every build answers with an evidence line, every review passes.
    static func agreeable() -> ScriptedDriver {
        ScriptedDriver { _, purpose in
            switch purpose {
            case .build: .answer("Done.\nLEVERAGE-EVIDENCE: proof.txt in the work folder", tokens: 10)
            case .review, .inspect: .answer("LEVERAGE-CRITERION 1: PASS\nLEVERAGE-NOTES: Fine.", tokens: 10)
            case .check: .answer("ready", tokens: 1)
            }
        }
    }

    /// What a failed run other than a ceiling stop paid for, as a token
    /// run's driver meters it; nothing by default, as a login's.
    private var paidOnFailure = RunSpent.none
    func payOnFailure(_ spent: RunSpent) { lock.withLock { paidOnFailure = spent } }

    func spent(by run: ToolRun) -> RunSpent {
        if case .failed(let failure, _) = run, !failure.isSpendCeiling { return lock.withLock { paidOnFailure } }
        return run.reported
    }

    func transcript(of run: ToolRun) -> HarnessTranscript? {
        switch run {
        case .answered(let answer): return answer.transcript
        case .failed(_, .process(let record)?):
            return lock.withLock { reader }.map { $0.transcript(standardOutput: record.standardOutput, outputFile: nil) }
                ?? .unreadable
        case .failed: return nil
        }
    }

    var runs: [Run] { lock.withLock { recorded } }
    var cancelledRuns: Int { lock.withLock { cancelled } }

    func execute(_ request: ToolRunRequest) async throws -> ToolRun {
        lock.withLock {
            recorded.append(Run(
                prompt: request.prompt, folder: request.folder, purpose: request.purpose,
                timeLimitSeconds: request.timeLimitSeconds, seatModel: request.seatModel,
                readableFolders: request.readableFolders, subagents: request.subagents))
        }
        // A scripted tool's output is its answer: one agent entry.
        func shown(_ text: String) -> HarnessTranscript { HarnessTranscript(entries: [.init(.agent, text)]) }
        switch await respond(request) {
        case .answer(let text, let tokens):
            return .answered(ToolAnswer(text: text, usage: RunUsage(outputTokens: tokens), transcript: shown(text)))
        case .answerSpending(let text, let tokens, let spend):
            return .answered(ToolAnswer(
                text: text, usage: RunUsage(outputTokens: tokens), spend: spend, transcript: shown(text)))
        case .fail(let failure):
            return .failed(failure, nil)
        case .failRun(let failure, let record):
            return .failed(failure, .process(record))
        case .block:
            do {
                try await Task.sleep(for: .seconds(600))
            } catch {
                lock.withLock { cancelled += 1 }
                throw error
            }
            return .failed(.timedOut, nil)
        }
    }
}

extension RunnerTiming {
    /// No waiting in tests: no long poll, a few milliseconds after an error,
    /// and no heartbeat unless a test asks for one.
    static func fast(heartbeatEvery: Duration = .seconds(3600)) -> RunnerTiming {
        RunnerTiming(
            nextWait: 0, errorPause: .milliseconds(5), idlePause: .milliseconds(5),
            heartbeatInterval: { _, _ in heartbeatEvery })
    }
}

/// A runner loop over a fake API, with its work folders in a temporary
/// folder.
struct Harness {
    let api = FakeAgentAPI()
    let folder: TemporaryFolder
    let workRoot: URL
    /// An existing folder a task's "Where the work is" can name.
    let existingWork: URL
    /// Where a mention reply or a recommendation gets its own folder, two
    /// levels down in the test's folder, so that a tool's `../..` stays in it.
    let isolatedRoot: URL

    init() throws {
        api.script { $0.reportCost = { _, _, _ in Fixture.done(.reportCost) } }
        folder = try TemporaryFolder(prefix: "leverage-runner")
        workRoot = folder.path("work-root")
        existingWork = try folder.folder("pricing-page")
        isolatedRoot = folder.path("isolated").appendingPathComponent("runs", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedRoot, withIntermediateDirectories: true)
    }

    func loop(
        _ role: SeatRole, driver: any ToolDriver, timing: RunnerTiming = .fast(), interruption: Interruption? = nil,
        continuing: WorkToContinue? = nil, redaction: TranscriptRedaction = .none,
        log: Log = Log(component: "runner-test", write: { _ in })
    ) -> RunnerLoop {
        RunnerLoop(
            role: role, api: api, driver: driver, workRoot: workRoot, home: folder.url.path,
            supportFolder: folder.path("support").path, timing: timing,
            interruption: interruption, continuing: continuing, isolatedRoot: isolatedRoot,
            redaction: redaction, transcriptRoot: transcriptRoot, log: log)
    }

    /// Where a builder's earlier runs' transcripts get their folder: the
    /// test's own folder, outside every work folder.
    var transcriptRoot: URL { folder.path("transcripts") }

    /// Every `record_transcript` the runner sent, in order, with its key.
    func transcriptBatches() throws -> [(key: String?, request: RecordTranscriptRequest)] {
        try calls(.recordTranscript).map { call in
            let body = try #require(call.body)
            let request = try LeverageJSON.decoder().decode(
                RecordTranscriptRequest.self, from: JSONEncoder().encode(body))
            return (call.key?.value, request)
        }
    }

    /// Every transcript entry the runner sent, once each, by position.
    func transcriptEntries() throws -> [TranscriptEntry] {
        var seen: [Int: TranscriptEntry] = [:]
        for batch in try transcriptBatches() {
            for entry in batch.request.entries { seen[entry.position] = entry }
        }
        return seen.keys.sorted().compactMap { seen[$0] }
    }

    /// `GET /v1/next` answers `items` in order and then stops the loop.
    func next(_ items: [NextItem], then loop: RunnerLoop) {
        let queue = Queue(items) {
            loop.stop()
            return NextItem(kind: .none)
        }
        api.script { $0.next = { _ in queue.next() } }
    }

    /// The operations called, in order.
    /// The operations called, in order, apart from the run transcript's
    /// (FR-200, FR-201), which a builder sends around each tool run and
    /// `TranscriptFlowTests` checks on their own.
    var operations: [ContractOperation] {
        api.calls.map(\.operation).filter { !Self.transcriptOperations.contains($0) }
    }

    static let transcriptOperations: Set<ContractOperation> = [.recordTranscript, .getTaskRuns, .getTaskRunTranscript]

    func calls(_ operation: ContractOperation) -> [FakeCall] {
        api.calls.filter { $0.operation == operation }
    }
}

/// Runs the loop to its end; a loop that does not end within the deadline
/// (times the run's patience) is stopped and the test fails.
func runToEnd(_ loop: RunnerLoop, deadline: Duration = .seconds(60)) async -> Int32 {
    let deadline = Patience.scaled(deadline)
    let run = Task { await loop.run() }
    let watchdog = Task {
        try await Task.sleep(for: deadline)
        Issue.record("the runner loop did not end within \(deadline)")
        loop.stop()
    }
    let code = await run.value
    watchdog.cancel()
    return code
}

/// Waits, a few milliseconds at a time, until `condition` holds, for at most
/// `deadline` times the run's patience.
func eventually(within deadline: Duration = .seconds(45), _ condition: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: Patience.scaled(deadline))
    while clock.now < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

extension FakeCall {
    var cid: String? { path["cid"] }
    var id: String? { path["id"] }
}
