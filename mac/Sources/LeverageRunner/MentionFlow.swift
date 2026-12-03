import Foundation
import LeverageKit

/// Answers one independently billed attempt. It has no access to the seat's held work.
///
/// Every call of an attempt is bounded by the attempt's deadline, the
/// `ends_at` that `start_mention` returns (FR-128), read once onto the
/// runner's monotonic clock: none is sent at or after it, none waits past
/// it, and so the seat is back to polling by then whatever the server
/// answers or the Mac's clock does. `start_mention` comes before there is an
/// attempt: it is sent again under its key for at most the attempt's length
/// from its first send (`mentionStartWindow`). An outcome the runner cannot
/// read is settled by the server's record under the same key, never
/// assumed. The attempt's cost is reported after its outcome, never before
/// it (FR-129).
///
/// | Step           | Call                          | Answer                                     | Next                |
/// |----------------|-------------------------------|--------------------------------------------|---------------------|
/// | material       | `get_mention`                 | usable material for this attempt           | run                 |
/// |                |                               | anything else                              | fail                |
/// | run            | the tool, until 10 s before   | an answer the runner can post              | create, or reply    |
/// |                |                               | a limit or a sign-out                      | cost (the helper's report ends it) |
/// |                |                               | a failure, or nothing it can post          | fail                |
/// | create         | `create_task`                 | its task / refused                         | reply with / without it |
/// |                |                               | pending                                    | created task        |
/// |                |                               | rejected                                   | fail                |
/// |                |                               | unread                                     | confirm create      |
/// | confirm create | `get_command`, the create key | its task / refused / pending / no such command | reply with / reply without / created task / fail |
/// | created task   | `get_mention`                 | `requested_task_id`                        | reply with it       |
/// | reply          | `reply_to_mention`            | completed                                  | cost                |
/// |                |                               | refused / rejected                         | fail                |
/// |                |                               | unread                                     | confirm reply       |
/// | confirm reply  | `get_command`, the reply key  | completed / refused or no such command     | cost / fail         |
/// | fail           | `fail_mention`                | anything                                   | cost                |
/// | cost           | `report_mention_cost`, by the deadline and `lateReportWindow` | taken, pending, refused or rejected | done |
/// |                |                               | anything else                              | kept, on disk too: `LateMentionCosts` |
///
/// Rejected is an answer about this request that the API gives before it
/// takes anything, such as `422 invalid`. Unread is an answer that cannot be
/// read. An answer that is not about this request, such as the release
/// permit's `503` or a `5xx`, is sent again under the same key until the
/// deadline (`FlowContext.Settles`). A pending task request has made
/// its task, whose contract is still being checked: the reply names it at
/// once rather than wait on a check that can outlast the attempt. At every
/// step, a deadline that passes first (5xx or network errors until then, a
/// request still in flight, a record that cannot be read) and any answer
/// the table does not name go to cost: the server's deadline ends the
/// attempt, and nothing is assumed.
struct MentionFlow: Sendable {
    let context: FlowContext
    let driver: any IsolatedToolDriver
    /// Cost reports the server has not taken yet, sent again apart from the
    /// loop and kept on disk for the seat's next run.
    let lateCosts: LateMentionCosts
    /// Starts whose outcome was not known when their window ended.
    let pendingStarts = PendingStarts()

    func run(_ mentionID: UUID) async throws -> Bool {
        guard let ids = try await start(mentionID) else { return false }
        try await answer(ids)
        return true
    }

    /// Answers one open attempt, by its deadline.
    private func answer(_ ids: Attempt) async throws {
        let prepared: Prepared?
        do {
            prepared = try await prepare(ids)
        } catch is CancellationError {
            await reportCostOnStop(costReport(.none, ids))
            throw CancellationError()
        }
        guard let prepared else {
            try await end(ids, paid: .none) { try await fail(ids) }
            return
        }
        let run: ToolRun
        do {
            defer { try? FileManager.default.removeItem(at: prepared.request.folder) }
            run = try await driver.executeIsolated(prepared.request)
        } catch is CancellationError {
            await reportCostOnStop(costReport(.none, ids))
            throw CancellationError()
        }

        let paid = driver.spent(by: run)
        let ceiling = if case .failed(let failure, _) = run { failure.isSpendCeiling } else { false }
        try await end(ids, paid: paid, ceiling: ceiling) {
            try Task.checkCancellation()
            switch run {
            case .failed(_, let evidence):
                if let evidence {
                    let now = context.timing.now()
                    // Check only the invocation's record. A sign-in probe would run the harness again.
                    if case .accountStopped(let outcome) = await context.interruption.decide(after: evidence, at: now,
                                                                                             probeSignIn: false) {
                        // The helper's report against this attempt ends it as interrupted.
                        context.state.accountStopped(Interruption.report(outcome, of: .mentionAttempt(ids.attemptID),
                                                                         at: now))
                        return
                    }
                }
                try await fail(ids)
            case .answered(let answer):
                if try await deliver(answer.text, ids, prepared: prepared) == .notPosted {
                    try await fail(ids)
                }
            }
        }
    }

    /// Opens the attempt. The server may take a start whose answer is lost,
    /// and answers a later send under the same key with that attempt; so
    /// it is sent again under its key, but only for `mentionAttemptLength`
    /// from its first send. An answer that cannot be read is settled by the
    /// server's record. A start whose outcome is still unknown then is kept
    /// with its key, and `reconcileStarts` reads its record while the seat
    /// goes on polling, so an attempt the last send opened is answered at
    /// once rather than left to its deadline.
    private func start(_ mentionID: UUID) async throws -> Attempt? {
        let api = context.api
        let key = IdempotencyKey()
        // Both clocks, before the first send: the Mac's clock may move before the answer arrives.
        let sent = PendingStarts.Start(mentionID: mentionID, key: key, wall: context.timing.now(),
                                       instant: context.timing.instant(),
                                       length: context.timing.mentionAttemptLength)
        switch try await context.command("start_mention", key: key, by: sent.window, {
            try await api.startMention(mentionID: mentionID, key: $0)
        }) {
        case .completed(let started?): return attempt(started, of: sent)
        case .unread, .completed(nil):
            switch try await context.receipt(key, by: sent.window) {
            case .value(let record):
                switch record.outcome {
                case .completed: return Self.started(in: record.result).map { attempt($0, of: sent) }
                case .refused: return nil
                case .pending: break
                }
            case .gone: return nil
            case .refused, .failed: break
            }
        case .refused, .rejected: return nil
        case .pending, .expired: break
        }
        pendingStarts.add(sent)
        return nil
    }

    /// Reads the record of each start whose outcome was unknown when its
    /// window ended, and answers an attempt one of them opened. A start
    /// the server never took, or refused, is forgotten; one whose record
    /// cannot be read now is read again at the loop's next turn, until the
    /// attempt it could have opened has ended.
    func reconcileStarts() async throws {
        for start in pendingStarts.all {
            let now = context.timing.instant()
            guard now < start.forgetAt else {
                pendingStarts.remove(start.key)
                continue
            }
            switch try await context.receipt(start.key, by: now + context.timing.lateReportWindow) {
            case .value(let record):
                pendingStarts.remove(start.key)
                guard record.outcome == .completed, let started = Self.started(in: record.result) else { continue }
                context.log.info("start_mention was taken after its window; answering its attempt")
                try await answer(attempt(started, of: start))
            case .gone: pendingStarts.remove(start.key)
            case .refused, .failed: continue
            }
        }
    }

    /// The attempt a start opened. Its deadline is `ends_at` read against
    /// the clocks taken before the first send, and never more than the
    /// attempt's length from now: moving the Mac's clock while the start
    /// was in flight lengthens nothing.
    private func attempt(_ started: MentionStartResult, of start: PendingStarts.Start) -> Attempt {
        let byEndsAt = start.instant + .seconds(started.endsAt.timeIntervalSince(start.wall))
        let byLength = context.timing.instant() + start.length
        return Attempt(mentionID: start.mentionID, attemptID: started.attemptID, deadline: min(byEndsAt, byLength))
    }

    /// The attempt in a `start_mention` record's result.
    private static func started(in result: JSONValue?) -> MentionStartResult? {
        guard let result, let data = try? LeverageJSON.encoder().encode(result) else { return nil }
        return try? LeverageJSON.decoder().decode(MentionStartResult.self, from: data)
    }

    private struct Attempt: Sendable {
        let mentionID: UUID
        let attemptID: UUID
        let deadline: ContinuousClock.Instant
    }

    private struct Prepared {
        let request: ToolRunRequest
        let material: MentionMaterial
        let nonce: String
        var wantsTask: Bool { material.taskRequest != nil }
    }

    /// Keeps the attempt's cost on disk at once, settles the attempt's
    /// outcome, then reports the cost: a stop meanwhile, also while the cost
    /// is being sent, still sends it under its key, and a runner that ends
    /// any other way, such as on a seat token that was replaced, leaves it
    /// for the seat's next run.
    private func end(_ ids: Attempt, paid: RunSpent, ceiling: Bool = false,
                     _ outcome: () async throws -> Void) async throws {
        let report = costReport(paid, ids, ceiling: ceiling)
        lateCosts.persist(report, context: context)
        do {
            try await outcome()
            try Task.checkCancellation()
            try await reportCost(report, by: ids.deadline)
        } catch is CancellationError {
            await reportCostOnStop(report)
            throw CancellationError()
        }
    }

    private func prepare(_ ids: Attempt) async throws -> Prepared? {
        let api = context.api
        guard case .value(let material) = try await context.read("get_mention", by: ids.deadline, {
            try await api.mention(mentionID: ids.mentionID, attemptID: ids.attemptID)
        }), material.attemptID == ids.attemptID else { return nil }

        // The selected project and all text are confined to the server's material for this attempt.
        // Refuse a response containing fields reserved for a broader kind of material.
        switch material.kind {
        case .chat:
            guard material.previous != nil, material.material == nil,
                  material.taskRequest == nil || material.requestedTaskID == nil else { return nil }
        case .task:
            guard material.previous == nil, material.material != nil, material.taskRequest == nil,
                  material.requestedTaskID == nil else { return nil }
        case .agent:
            guard material.previous == nil, material.material == nil, material.taskRequest == nil,
                  material.requestedTaskID == nil else { return nil }
        }

        let nonce = JobPrompts.makeNonce()
        let prompt = try MentionPrompt.render(material, wantsTask: material.taskRequest != nil, nonce: nonce)
        guard ProcessToolDriver.tooLong(prompt) == nil,
              let left = context.timeLeft(until: ids.deadline),
              let seconds = CheckJob.timeLimit(left: left.timeInterval),
              let folder = WorkFolder.makeIsolatedFolder("mention", root: context.isolatedRoot) else { return nil }
        let request = ToolRunRequest(prompt: prompt, folder: folder, purpose: .check,
                                     timeLimitSeconds: seconds, seatModel: true)
        return Prepared(request: request, material: material, nonce: nonce)
    }

    /// Whether the answer was posted, as far as the server's record says.
    private enum Delivery: Equatable {
        case posted
        /// The server did not take it: the attempt is still open, unless its deadline passed.
        case notPosted
        /// Not known by the deadline, which ends the attempt either way.
        case unknown
    }

    /// Posts the answer. A refused task request still posts the reply.
    private func deliver(_ text: String, _ ids: Attempt, prepared: Prepared) async throws -> Delivery {
        guard let output = MentionPrompt.parse(text, nonce: prepared.nonce, material: prepared.material,
                                               wantsTask: prepared.wantsTask) else { return .notPosted }
        let api = context.api
        let taskID: UUID?
        if let proposal = output.proposal {
            let request = CreateTaskRequest(title: proposal.title, details: proposal.details, criteria: proposal.criteria,
                                            mentionID: ids.mentionID, attemptID: ids.attemptID)
            // The server applies the requested project and consumes the request once, and only
            // while this attempt is open: a request that arrives after Ask again started another
            // attempt is refused, never used for it. Retries keep this attempt's key.
            let taskKey = key("task", id: ids.attemptID)
            switch try await context.command("create_task", key: taskKey, by: ids.deadline, {
                try await api.createTask(request, key: $0)
            }) {
            case .completed(let created?): taskID = created.taskID
            case .refused: taskID = nil
            case .pending:
                guard let created = try await createdTask(ids) else { return .unknown }
                taskID = created
            case .rejected: return .notPosted
            case .expired: return .unknown
            case .unread, .completed(nil):
                switch try await context.receipt(taskKey, by: ids.deadline) {
                case .value(let record):
                    switch record.outcome {
                    case .refused: taskID = nil
                    case .completed:
                        guard let created = Self.taskID(in: record.result) else { return .unknown }
                        taskID = created
                    case .pending:
                        guard let created = try await createdTask(ids) else { return .unknown }
                        taskID = created
                    }
                case .gone: return .notPosted
                case .refused, .failed: return .unknown
                }
            }
        } else {
            // The server's receipt identifies a created task even while its contract is checked.
            taskID = prepared.material.requestedTaskID
        }
        let reply = MentionReplyRequest(attemptID: ids.attemptID, text: output.text, mentions: output.mentions ?? [],
                                        newTaskID: taskID)
        let replyKey = key("reply", id: ids.attemptID)
        switch try await context.command("reply_to_mention", key: replyKey, by: ids.deadline, {
            try await api.replyToMention(mentionID: ids.mentionID, reply, key: $0)
        }) {
        case .completed: return .posted
        case .refused, .rejected: return .notPosted
        case .pending, .expired: return .unknown
        case .unread:
            switch try await context.receipt(replyKey, by: ids.deadline) {
            case .value(let record):
                switch record.outcome {
                case .completed: return .posted
                case .refused: return .notPosted
                case .pending: return .unknown
                }
            case .gone: return .notPosted
            case .refused, .failed: return .unknown
            }
        }
    }

    /// The created task in a `create_task` record's result.
    private static func taskID(in result: JSONValue?) -> UUID? {
        guard case .object(let fields)? = result, case .string(let id)? = fields["task_id"] else { return nil }
        return UUID(uuidString: id)
    }

    /// The task a pending task request has made, while its contract is
    /// checked: the attempt's material names it as `requested_task_id`.
    private func createdTask(_ ids: Attempt) async throws -> UUID? {
        let api = context.api
        guard case .value(let material) = try await context.read("get_mention", by: ids.deadline, {
            try await api.mention(mentionID: ids.mentionID, attemptID: ids.attemptID)
        }), material.attemptID == ids.attemptID else { return nil }
        return material.requestedTaskID
    }

    /// Ends the open attempt at once (FR-128), so the owner sees Ask again
    /// instead of the reply line until the deadline. An answer that cannot
    /// be read is settled by the server's record: a failure it never took
    /// is sent again under the same key. A failure the server refuses, or
    /// has not taken by the deadline, leaves the attempt to that deadline.
    /// It is not a failed tool run and never stops the seat.
    private func fail(_ ids: Attempt) async throws {
        let api = context.api
        let request = MentionFailRequest(attemptID: ids.attemptID)
        let failKey = key("fail", id: ids.attemptID)
        while true {
            guard case .unread = try await context.command("fail_mention", key: failKey, by: ids.deadline, {
                try await api.failMention(mentionID: ids.mentionID, request, key: $0)
            }) else { return }
            guard case .gone = try await context.receipt(failKey, by: ids.deadline) else { return }
            try await context.pause(until: ids.deadline)
        }
    }

    /// The attempt's one cost report (FR-129), under its own key.
    private func costReport(_ paid: RunSpent, _ ids: Attempt, ceiling: Bool = false) -> LateMentionCosts.Report {
        LateMentionCosts.Report(
            mentionID: ids.mentionID, key: key("cost", id: ids.attemptID),
            request: MentionCostRequest(attemptID: ids.attemptID, tokens: paid.tokens, spend: paid.spend,
                                        runCeilingReached: ceiling))
    }

    /// Sends the cost report by the deadline, and for at most
    /// `lateReportWindow`; a report the server has not taken by then stays
    /// kept and is sent again later under the same key.
    private func reportCost(_ report: LateMentionCosts.Report, by deadline: ContinuousClock.Instant) async throws {
        let window = context.timing.instant() + context.timing.lateReportWindow
        switch try await LateMentionCosts.send(report, by: min(deadline, window), context: context) {
        case .settled: lateCosts.forget(report)
        case .notTaken: lateCosts.keep(report, context: context)
        }
    }

    /// Stopping a child can still leave completed provider requests. Try the same
    /// key inside the runner's stop grace, where cancellation of the child cannot cancel the send;
    /// a report not taken by then is kept on disk for the seat's next run.
    private func reportCostOnStop(_ report: LateMentionCosts.Report) async {
        let context = context
        let lateCosts = lateCosts
        await Task.detached {
            let grace = context.timing.instant() + .seconds(2)
            if (try? await LateMentionCosts.send(report, by: grace, context: context)) ?? .notTaken == .settled {
                lateCosts.forget(report)
            } else {
                lateCosts.persist(report, context: context)
            }
        }.value
    }

    private func key(_ operation: String, id: UUID) -> IdempotencyKey {
        IdempotencyKey("mention-\(operation)-\(id.contractString)")!
    }
}

/// Mention cost reports the server has not taken yet. FR-129 counts a late
/// report for its own attempt, so each is sent again under its own key,
/// apart from the loop, until the server takes, refuses or rejects it: an
/// outage of `report_mention_cost` holds up neither an attempt's ending nor
/// the next item.
///
/// Each report is written to its own file as soon as the run's usage is
/// known, before the reply or the failure is sent, in the seat's folder
/// `<support folder>/mention-costs/<seat id>` (the support folder is where
/// the runner keeps its marks of paid recommendation attempts): the ids,
/// the key and the usage, no secret. The file goes once the server has
/// answered the report for good. A report still unsent when the runner
/// ends, whatever ends it, is sent by the seat's next run, which reads its
/// folder when it starts. A seat's id belongs to one workspace, so no run
/// of another seat or workspace reads or removes it. Each kept report is
/// tried for `lateReportWindow` in turn, so one the server keeps failing
/// holds back no other.
final class LateMentionCosts: @unchecked Sendable {
    struct Report: Sendable, Equatable {
        let mentionID: UUID
        let key: IdempotencyKey
        let request: MentionCostRequest
    }

    /// What one send of a report came to.
    enum Answer: Equatable {
        /// Taken, pending, refused or rejected: settled for good.
        case settled
        /// Not answered by the deadline, or an answer that cannot be read.
        case notTaken
    }

    private let lock = NSLock()
    private var reports: [Report] = []
    private var sender: Task<Void, Never>?
    private var stopped = false
    private let folder: URL?

    /// `folder` nil keeps reports in memory only.
    init(folder: URL?) { self.folder = folder }

    /// Starts sending the reports an earlier run kept on disk.
    func resume(context: FlowContext) {
        guard let folder else { return }
        let found = Self.kept(in: folder)
        guard !found.isEmpty else { return }
        context.log.info("sending \(found.count) mention cost report(s) kept by an earlier run")
        lock.withLock {
            guard !stopped else { return }
            for report in found where !reports.contains(report) { reports.append(report) }
            startSending(context)
        }
    }

    /// Keeps `report` on disk, and starts sending it again unless the
    /// runner is ending.
    func keep(_ report: Report, context: FlowContext) {
        persist(report, context: context)
        lock.withLock {
            guard !stopped else { return }
            if !reports.contains(report) { reports.append(report) }
            startSending(context)
        }
    }

    /// Keeps `report` on disk only, for the seat's next run.
    func persist(_ report: Report, context: FlowContext) {
        guard let folder else { return }
        do {
            try Self.store(report, in: folder)
        } catch {
            context.log.error("a mention cost report could not be kept on disk: \(FlowContext.describe(error))")
        }
    }

    /// Removes the file of a report the server has answered for good.
    func forget(_ report: Report) {
        if let folder { Self.forget(report, in: folder) }
    }

    /// Ends the sending, as the runner ends. What is unsent stays on disk.
    func stop() {
        let sending = lock.withLock {
            stopped = true
            return sender
        }
        sending?.cancel()
    }

    /// Under `lock`.
    private func startSending(_ context: FlowContext) {
        guard sender == nil, !reports.isEmpty else { return }
        sender = Task { await self.sendKept(context) }
    }

    /// What the server answered `report` by `deadline`. An answer that
    /// cannot be read is sent again under its key, which returns the
    /// server's first outcome.
    static func send(_ report: Report, by deadline: ContinuousClock.Instant, context: FlowContext) async throws -> Answer {
        let api = context.api
        switch try await context.command("report_mention_cost", key: report.key, by: deadline, {
            try await api.reportMentionCost(mentionID: report.mentionID, report.request, key: $0)
        }) {
        case .completed, .pending, .refused, .rejected: return .settled
        case .unread, .expired: return .notTaken
        }
    }

    private func sendKept(_ context: FlowContext) async {
        while !Task.isCancelled {
            let next = lock.withLock { () -> Report? in
                guard let first = reports.first else {
                    sender = nil
                    return nil
                }
                return first
            }
            guard let report = next else { return }
            let window = context.timing.instant() + context.timing.lateReportWindow
            switch (try? await Self.send(report, by: window, context: context)) ?? .notTaken {
            case .settled:
                forget(report)
                lock.withLock { reports.removeAll { $0.key == report.key } }
            case .notTaken:
                // To the back: the next one is tried before this one again.
                lock.withLock {
                    if let index = reports.firstIndex(where: { $0.key == report.key }) {
                        reports.append(reports.remove(at: index))
                    }
                }
                try? await Task.sleep(for: context.timing.errorPause)
            }
        }
    }

    /// The folder of one seat's kept reports:
    /// `<support folder>/mention-costs/<seat id>`. A seat's id is its
    /// workspace's alone, so no run of another seat or workspace reads it.
    static func folder(supportFolder: String, seatID: UUID) -> URL {
        URL(fileURLWithPath: supportFolder, isDirectory: true).appendingPathComponent("mention-costs", isDirectory: true)
            .appendingPathComponent(seatID.contractString, isDirectory: true)
    }

    /// A kept report on disk: the ids, the key and the usage, no secret.
    private struct Stored: Codable {
        let mentionID: UUID
        let key: String
        let attemptID: UUID
        let tokens: Int
        let spend: Decimal
        let runCeilingReached: Bool

        enum CodingKeys: String, CodingKey {
            case key, tokens, spend
            case mentionID = "mention_id"
            case attemptID = "attempt_id"
            case runCeilingReached = "run_ceiling_reached"
        }
    }

    private static func file(_ key: IdempotencyKey, in folder: URL) -> URL {
        folder.appendingPathComponent("\(key.value).json")
    }

    /// Writes `report` to a file of its own, readable by the owner only.
    static func store(_ report: Report, in folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let stored = Stored(mentionID: report.mentionID, key: report.key.value, attemptID: report.request.attemptID,
                            tokens: report.request.tokens, spend: report.request.spend,
                            runCeilingReached: report.request.runCeilingReached == true)
        let target = file(report.key, in: folder)
        try JSONEncoder().encode(stored).write(to: target, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }

    /// Removes the file of a report the server has answered for good.
    static func forget(_ report: Report, in folder: URL) {
        try? FileManager.default.removeItem(at: file(report.key, in: folder))
    }

    /// The reports kept on disk, in the order of their keys.
    static func kept(in folder: URL) -> [Report] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted().compactMap { name in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let stored = try? JSONDecoder().decode(Stored.self, from: data),
                  let key = IdempotencyKey(stored.key) else { return nil }
            return Report(mentionID: stored.mentionID, key: key, request: MentionCostRequest(
                attemptID: stored.attemptID, tokens: stored.tokens, spend: stored.spend,
                runCeilingReached: stored.runCeilingReached))
        }
    }
}

/// Mention starts whose outcome was not known when their window ended,
/// each with its key and the clocks read before its first send.
final class PendingStarts: @unchecked Sendable {
    struct Start: Sendable {
        let mentionID: UUID
        let key: IdempotencyKey
        /// The Mac's clock and the monotonic clock, before the first send.
        let wall: Date
        let instant: ContinuousClock.Instant
        /// The attempt's length.
        let length: Duration
        /// The end of the start's window.
        var window: ContinuousClock.Instant { instant + length }
        /// When any attempt it could have opened has ended.
        var forgetAt: ContinuousClock.Instant { window + length }
    }

    private let lock = NSLock()
    private var starts: [Start] = []

    var all: [Start] { lock.withLock { starts } }
    func add(_ start: Start) { lock.withLock { starts.append(start) } }
    func remove(_ key: IdempotencyKey) { lock.withLock { starts.removeAll { $0.key == key } } }
}

extension Duration {
    /// The duration in seconds, as a `TimeInterval`.
    var timeInterval: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
