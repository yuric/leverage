import Foundation
import LeverageKit
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// How the runner exits. The helper reads the code.
enum RunnerExit: Int32, Sendable {
    /// Stopped, after giving back what it held (CL-23).
    case stopped = 0
    /// The environment is incomplete or refused (`RunnerConfiguration`).
    case configuration = 1
    /// `401`: the seat's token is no longer good.
    case unauthenticated = 3
    /// Three failed tool runs in a row, or three flows in a row that gave
    /// their work back (CL-22).
    case toolFailures = 4
    /// The account stopped: a limit or a sign-out. The report line is on
    /// standard output (HD-6).
    case accountStopped = 5
}

/// The work a run is started to continue (HD-1, HD-9).
enum WorkToContinue: Equatable, Sendable {
    case task(UUID)
    case review(UUID)
}

/// The loop's timing. Nothing in it sleeps longer than 2 seconds between
/// calls, also after an error (CL-31): the waiting is done by the long
/// poll of `GET /v1/next`.
struct RunnerTiming: Sendable {
    /// `GET /v1/next?wait=`, at most 30.
    var nextWait: Int
    /// The pause after an error before the next call.
    var errorPause: Duration
    /// The pause after an item the seat cannot act on, a refused claim, or
    /// work the seat gave back, since the item repeats until the seat acts
    /// and the server offers released work straight back.
    var idlePause: Duration
    /// The wait before the next heartbeat, from the lease's end and now.
    var heartbeatInterval: @Sendable (_ leaseDueAt: Date, _ now: Date) -> Duration
    /// While a job's tool runs, `GET /v1/next` with no wait this often, so
    /// that the seat keeps counting as polling (RD-15).
    var jobPollInterval: Duration = .seconds(30)
    /// How the job poll waits; a test gives a clock of its own.
    var pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// The time now, which a job's time limit and a mention attempt's
    /// deadline are measured from (RD-34, FR-128); the attempt's only once.
    var now: @Sendable () -> Date = { Date() }
    /// The runner's monotonic clock. A mention attempt's deadline is
    /// converted to it once, when the attempt starts, so that moving the
    /// Mac's clock never lengthens or shortens what is left (FR-128).
    var instant: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    /// How long one try of a mention's cost report may take; a report not
    /// taken by then is sent again apart from the loop (FR-129).
    var lateReportWindow: Duration = .seconds(5)
    /// A mention attempt's length, ten minutes (FR-128): how long its start
    /// is sent again under its key from its first send, and the most the
    /// runner gives an attempt from the start's answer, whatever the Mac's
    /// clock says.
    var mentionAttemptLength: Duration = .seconds(600)
    /// How long one send of a run's transcript, or one read of an earlier
    /// run's, may take: recording never holds up the build (FR-200).
    var transcriptSendLimit: Duration = TranscriptRecorder.standardSendLimit

    static let standard = RunnerTiming(
        nextWait: 30, errorPause: .seconds(1), idlePause: .seconds(1), heartbeatInterval: thirdOfWhatIsLeft)

    /// A third of the lease that is left, between 1 second and 10 minutes:
    /// a 60-minute lease is renewed every 10 minutes, so two heartbeats may
    /// be lost before it ends.
    static let thirdOfWhatIsLeft: @Sendable (Date, Date) -> Duration = { due, now in
        let third = (due.timeIntervalSince(now) / 3).rounded(.down)
        return .seconds(Int(min(max(third, 1), 600)))
    }
}

/// What one seat does with each next item. A builder handles its task,
/// its approved actions and any answer for the task it holds. A reviewer
/// handles its review. A planner or an orchestrator handles jobs. General
/// can do each of these in the same loop. Any seat reads the outcome of a
/// command. A stop ends the tool and flow and gives back the held work (CL-23).
final class RunnerLoop: @unchecked Sendable {
    /// How long a stop waits to give back what the seat holds. The tool is
    /// given 5 seconds to end before it is forced (Subprocess's grace
    /// period), and the helper ends the runner's group
    /// `StopTimings.runnerStopGrace` (10 seconds) after it asked it to stop
    /// (CL-23), so 4 seconds are left for one call.
    static let giveBackLimit: Duration = StopTimings.runnerGiveBack

    private let providerTables: ProviderTables
    private let role: SeatRole
    private let context: FlowContext
    private let lock = NSLock()
    private var stopping = false
    private var working: Task<RunnerExit, Never>?
    private let continuing: WorkToContinue?
    /// The seat the run is for, which scopes its kept cost reports; nil
    /// keeps them in memory only.
    private let seatID: UUID?

    init(
        role: SeatRole, api: any AgentAPI, driver: any ToolDriver, workRoot: URL, home: String,
        supportFolder: String, timing: RunnerTiming = .standard, interruption: Interruption? = nil, continuing: WorkToContinue? = nil,
        seatID: UUID? = nil, providerTables: ProviderTables = .generated, isolatedRoot: URL? = nil,
        redaction: TranscriptRedaction = .none, transcriptRoot: URL? = nil, log: Log
    ) {
        self.seatID = seatID
        self.providerTables = providerTables
        self.role = role
        self.continuing = continuing
        context = FlowContext(
            api: api, driver: driver, timing: timing, log: log, state: RunnerState(), workRoot: workRoot, home: home,
            supportFolder: supportFolder,
            interruption: interruption ?? Interruption(provider: .claude, hasCredential: false),
            isolatedRoot: isolatedRoot ?? FileManager.default.temporaryDirectory,
            redaction: redaction, transcriptRoot: transcriptRoot ?? FileManager.default.temporaryDirectory)
    }

    /// The report of the account that stopped, when `run()` returned 5.
    var endReport: RunEndReport? { context.state.accountStop }

    /// Continues the work it was started with, if any, then runs until
    /// stopped, unauthenticated, three tool runs failed in a row, three
    /// flows in a row gave their work back, or the account stopped; returns
    /// the exit code.
    func run() async -> Int32 {
        let task = Task { await loop() }
        let stopped = lock.withLock {
            working = task
            return stopping
        }
        if stopped { task.cancel() }
        let exit = await task.value
        if exit == .stopped {
            // A task of its own, so the stop's cancellation does not reach it,
            // under `giveBackLimit`.
            await Task {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { await self.giveBack() }
                    group.addTask { try? await Task.sleep(for: Self.giveBackLimit) }
                    await group.next()
                    group.cancelAll()
                }
            }.value
        }
        context.log.info("exiting with code \(exit.rawValue)")
        return exit.rawValue
    }

    /// Asks the loop to stop; safe from any thread, a signal handler's queue
    /// included.
    func stop() {
        let task = lock.withLock {
            stopping = true
            return working
        }
        task?.cancel()
    }

    private func loop() async -> RunnerExit {
        let api = context.api
        if Task.isCancelled || lock.withLock({ stopping }) { return .stopped }
        // Verified or best-effort (FR-131, the owner's decision of 2026-12-03).
        let harness = providerTables.harness(for: context.interruption.provider)
        let isolation = harness?.replyIsolation ?? .none
        let isolatedDriver = isolation != .none ? context.driver as? any IsolatedToolDriver : nil
        let recommendationDriver = role.actsAs(.orchestrator) ? isolatedDriver : nil
        var capabilities: [SeatCapability] = []
        if isolatedDriver != nil { capabilities.append(.mention) }
        if recommendationDriver != nil { capabilities.append(.proposeSolutions) }
        // The run's harness has an image tool (FR-038, its descriptor's
        // has_image_tool): a waiting picture prompt can go on.
        if harness?.hasImageTool == true { capabilities.append(.imageTool) }
        do {
            let declaration = CapabilityDeclaration(capabilities)
            guard case .completed = try await context.command("declare_capabilities", {
                try await api.declareCapabilities(declaration, key: $0)
            }) else { return .configuration }
        } catch RunnerStop.unauthenticated {
            return .unauthenticated
        } catch {
            if Task.isCancelled { return .stopped }
            return .configuration
        }
        let builder = BuilderFlow(context: context)
        let reviewer = ReviewerFlow(
            context: context, canRunReview: role != .general || ProviderTables.generated.canReview(context.interruption.provider))
        let jobs = JobFlow(context: context, isolatedDriver: recommendationDriver)
        // Cost reports an earlier run kept are sent whatever this run can reply to (FR-129).
        let lateCosts = LateMentionCosts(folder: seatID.map {
            LateMentionCosts.folder(supportFolder: context.supportFolder, seatID: $0)
        })
        lateCosts.resume(context: context)
        defer { lateCosts.stop() }
        let mentions = isolatedDriver.map { MentionFlow(context: context, driver: $0, lateCosts: lateCosts) }
        if let continuing {
            let settled = await settle {
                switch continuing {
                case .task(let id): _ = try await builder.continueTask(id, acknowledgement: .whenAsked)
                case .review(let id): _ = try await reviewer.continueReview(id, acknowledgement: .whenAsked)
                }
            }
            if let exit = settled { return exit }
        }
        while true {
            // `stopping` too: a stop before `run()` records the task has
            // nothing to cancel yet.
            if Task.isCancelled || lock.withLock({ stopping }) { return .stopped }
            // A start whose answer was lost may have opened an attempt (FR-128).
            if let mentions, !mentions.pendingStarts.all.isEmpty,
               let exit = await settle({ try await mentions.reconcileStarts() }) { return exit }
            let item: NextItem
            let asked = ContinuousClock.now
            do {
                item = try await api.next(wait: context.timing.nextWait)
            } catch {
                switch CallError(error) {
                case .cancelled: return .stopped
                case .unauthenticated: return .unauthenticated
                case .workspaceLocked:
                    try? await Task.sleep(for: context.timing.errorPause)
                    continue
                case .retry, .fatal:
                    context.log.warning("get_next failed: \(FlowContext.describe(error))")
                    try? await Task.sleep(for: context.timing.errorPause)
                    continue
                }
            }
            let settled = await settle {
                let acted = try await act(on: item, builder: builder, reviewer: reviewer, jobs: jobs, mentions: mentions)
                // A `none` that came back at once, from a server that did not
                // hold the long poll, is not asked again at once either.
                let hurried = item.kind == .none && context.timing.nextWait > 0
                    && ContinuousClock.now - asked < .seconds(1)
                if !acted || hurried { try await Task.sleep(for: context.timing.idlePause) }
            }
            if let exit = settled { return exit }
        }
    }

    /// Runs one step of the loop and says whether the run ends: on a `401`,
    /// a stop, an account that stopped (HD-6), three failed tool runs in a
    /// row, or three flows in a row that gave their work back (CL-22). Any
    /// other error is logged and paused after.
    private func settle(_ step: () async throws -> Void) async -> RunnerExit? {
        do {
            try await step()
        } catch RunnerStop.unauthenticated {
            return .unauthenticated
        } catch {
            if case .cancelled = CallError(error) { return .stopped }
            context.log.error("the flow failed: \(FlowContext.describe(error))")
            try? await Task.sleep(for: context.timing.errorPause)
        }
        if context.state.accountStop != nil {
            context.log.warning("the account stopped; the run ends and the helper reports it")
            return .accountStopped
        }
        if context.state.consecutiveToolFailures >= 3 {
            context.log.error("three tool runs in a row failed")
            return .toolFailures
        }
        if context.state.consecutiveGiveBacks >= 3 {
            // The server offers released work straight back to this seat,
            // so going on would claim and give back the same work for ever.
            let last = Self.name(context.state.lastGiveBack)
            context.log.error("three flows in a row gave their work back, the last one \(last)")
            return .toolFailures
        }
        return nil
    }

    private static func name(_ work: RunnerState.Held) -> String {
        switch work {
        case .nothing: "nothing"
        case .task(let id): "task \(id.contractString)"
        case .review(let id): "review \(id.contractString)"
        }
    }

    /// Acts on one item; false when there was nothing to do with it, or
    /// when the seat gave the work back: the loop then pauses before it
    /// asks again, since the server offers the same work at once.
    private func act(on item: NextItem, builder: BuilderFlow, reviewer: ReviewerFlow, jobs: JobFlow,
                     mentions: MentionFlow?) async throws -> Bool {
        switch item.kind {
        case .none:
            return true
        case .command:
            // A command of this seat whose outcome changed after the seat
            // stopped waiting on it (a planner's contract, a refused submit
            // the owner let through): reading it once clears the item.
            guard let id = item.id, let key = IdempotencyKey(id) else { return false }
            let api = context.api
            _ = try await context.read("get_command") { try await api.command(key: key) }
            return true
        case .job where role.actsAs(.planner) || role.actsAs(.orchestrator):
            // A held job with no usable result may be offered until its timeout.
            guard let end = try await jobs.claim() else { return false }
            return end != .ended
        case .task where role.actsAs(.builder):
            guard let end = try await builder.claim() else { return false }
            return end != .released
        case .action where role.actsAs(.builder):
            guard let id = item.id.flatMap(UUID.init(uuidString:)) else { return false }
            return try await FinishingFlow(context: context).continueTask(id) != .released
        case .answer where item.answerKind == .access:
            guard let requestID = item.id.flatMap(UUID.init(uuidString:)), let taskID = item.taskID else { return false }
            let api = context.api
            if case .value = try await context.read("get_access_response", {
                try await api.getAccessResponse(taskID: taskID, requestID: requestID)
            }) { return true }
            return false
        case .answer where role.actsAs(.builder):
            // Older question notifications name only the question. Use the task this runner
            // is holding. Its blocking question waits inside BuilderFlow.
            guard let questionID = item.id.flatMap(UUID.init(uuidString:)),
                  case .task(let taskID) = context.state.held else { return false }
            let api = context.api
            if case .value = try await context.read("get_question", {
                try await api.getQuestion(taskID: taskID, questionID: questionID)
            }) { return true }
            return false
        case .rework, .resume, .briefingChanged:
            if item.kind == .briefingChanged, role.actsAs(.reviewer), let reviewID = item.reviewID {
                return try await reviewer.continueReview(reviewID) != .released
            }
            guard role.actsAs(.builder), item.reviewID == nil,
                  let id = item.id.flatMap(UUID.init(uuidString:)) else { return false }
            return try await builder.continueTask(id) != .released
        case .review where role.actsAs(.reviewer):
            guard let end = try await reviewer.claim() else { return false }
            return end != .released
        case .mention:
            guard let mentions, let id = item.id.flatMap(UUID.init(uuidString:)) else { return false }
            return try await mentions.run(id)
        case .answer, .job, .task, .action, .review:
            return false
        }
    }

    /// Gives back what the seat holds: the task with `stopping`, or the
    /// review (CL-23). One attempt each; a refusal is fine (the lease may
    /// have ended meanwhile).
    private func giveBack() async {
        let api = context.api
        do {
            switch context.state.held {
            case .nothing:
                return
            case .task(let id):
                _ = try await context.handingOver(id) {
                    try await context.command("release_task") {
                        try await api.releaseTask(taskID: id, reason: .stopping, key: $0)
                    }
                }
            case .review(let id):
                _ = try await context.command("release_review") { try await api.releaseReview(reviewID: id, key: $0) }
            }
            context.state.hold(.nothing)
        } catch {
            context.log.warning("could not give back what the seat held: \(FlowContext.describe(error))")
        }
    }
}

extension RunnerLoop {
    /// Turns each signal into `stop()`. The handlers run on a queue, never
    /// inside the signal itself, and outside the main actor (main.swift's
    /// top level is the main actor's, and a handler isolated to it would
    /// trap when the queue calls it). Keep the sources for as long as the
    /// loop runs.
    ///
    /// Returns once every source is registered (`StopSignals.install`).
    func stopOnSignals(_ numbers: [Int32]) -> [any DispatchSourceSignal] {
        StopSignals.install(numbers, log: context.log) { [self] in stop() }
    }
}
