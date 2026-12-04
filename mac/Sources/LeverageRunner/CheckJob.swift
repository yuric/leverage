import Foundation
import LeverageKit

/// What a job's run came to.
enum JobRunEnd: Equatable, Sendable {
    /// A result to submit, once.
    case result(JobResultRequest)
    /// No result: no verdict, or no draft, and no time left to ask again.
    /// Nothing is sent, and the job runs into its timeout (RD-31).
    case noResult
    /// The account stopped (a limit or a sign-out): nothing is submitted
    /// and the run ends with this report (HD-6, RD-40).
    case accountStopped(RunEndReport)
}

/// One rule-check job: the prompt, the tool run in check mode in a new empty
/// folder, the verdict, and the tokens and spend (RD-32, RD-33). One more
/// tool run if no verdict came and time is left, unless `allowsSecondRun` is
/// off. No result is sent without a verdict.
struct CheckJob: Sendable {
    let context: FlowContext
    /// False for the eval, which makes its own second try (RV-6).
    var allowsSecondRun = true

    /// How long before `run_due_at` the tool is ended (RD-34).
    static let endsBeforeDue: TimeInterval = 10
    /// The shortest time a tool run is started with: less is not enough for
    /// a tool to answer (the inventory's probes took 6 to 7 seconds), so the
    /// job is left to its timeout instead.
    static let minimumRunSeconds = 15

    /// Runs the job `claim` carries; the tool is ended 10 seconds before
    /// `claim.runDueAt` (RD-34).
    func run(_ claim: JobClaim, input: RuleCheckJobInput) async throws -> JobRunEnd {
        let material = input.material
        let action: (kind: ActionKind, description: String)?
        if input.hook == .actionRequested {
            guard let kind = input.inputs["action_kind"]?.stringValue.flatMap(ActionKind.init(rawValue:)),
                  let description = input.inputs["action_description"]?.stringValue else {
                context.log.warning("job \(claim.jobID.contractString): action gate has no action")
                return .noResult
            }
            action = (kind, description)
        } else {
            action = nil
        }
        // Every attempt's tokens and spend: an answer's, and what a failed
        // token run paid for (FR-077). A login's failed run adds nothing.
        var paid = RunSpent.none
        var ceilingReached = false
        attempts: for attempt in 1...(allowsSecondRun ? 2 : 1) {
            guard let limit = Self.timeLimit(runDueAt: claim.runDueAt, now: context.timing.now()),
                  limit >= Self.minimumRunSeconds else {
                context.log.info("job \(claim.jobID.contractString): no time left for a tool run")
                break
            }
            let nonce = JobPrompts.makeNonce()
            let prompt = JobPrompts.check(material: material, nonce: nonce, action: action)
            if let reason = JobToolRun.tooLong(prompt) {
                // The same material makes a prompt as long every time: no
                // second run is tried, nothing is sent, and the job runs into
                // its timeout, like every attempt after it.
                context.state.toolFailed()
                context.log.warning("job \(claim.jobID.contractString): \(reason)")
                break
            }
            let ran = try await JobToolRun.run(prompt, job: claim.jobID, timeLimit: limit, context: context)
            paid = paid.adding(ran.failedSpent)
            switch ran.result {
            case .answered(let answer):
                paid = paid.adding(RunSpent(tokens: answer.usage.tokens, spend: answer.spend))
                if let verdict = VerdictParser.parse(
                    answer.text, nonce: nonce, mayAnswerNotApplicable: material.mayAnswerNotApplicable) {
                    context.state.toolAnswered()
                    // Spend is 0 for a login (RD-32, CL-11), and a token's
                    // is priced from the model catalog (FR-077).
                    return .result(JobResultRequest(
                        result: .ruleCheck(verdict), tokens: paid.tokens, spend: paid.spend))
                }
                context.state.toolFailed()
                context.log.warning("job \(claim.jobID.contractString), run \(attempt): no verdict")
            case .failed(let failure) where failure.isSpendCeiling:
                // A second run would spend again past the ceiling.
                context.state.toolFailed()
                context.log.warning("job \(claim.jobID.contractString), run \(attempt): \(failure)")
                ceilingReached = true
                break attempts
            case .failed(let failure):
                context.state.toolFailed()
                context.log.warning("job \(claim.jobID.contractString), run \(attempt): \(failure)")
            case .accountStopped(let report):
                try await JobToolRun.reportUnsent(
                    paid, ceilingReached: false, taskID: input.taskID, job: claim.jobID, context: context)
                return .accountStopped(report)
            }
        }
        // No verdict, so no result carries what the runs paid for.
        try await JobToolRun.reportUnsent(
            paid, ceilingReached: ceilingReached, taskID: input.taskID, job: claim.jobID, context: context)
        return .noResult
    }

    /// The whole seconds a tool run of the job may take at `now`: until 10
    /// seconds before `runDueAt`. Nil when less than one second is left.
    static func timeLimit(runDueAt: Date, now: Date) -> Int? {
        timeLimit(left: runDueAt.timeIntervalSince(now))
    }

    /// The same, from the seconds `left` until the run is due.
    static func timeLimit(left due: TimeInterval) -> Int? {
        let left = (due - endsBeforeDue).rounded(.down)
        guard left >= 1, left.isFinite else { return nil }
        return Int(min(left, Double(Int32.max)))
    }
}

/// One tool run of a job, shared by `CheckJob` and `DraftJob`: in check mode
/// (read-only, the answering check's arguments) with the seat's model when
/// one is set, in a new empty folder made for the run and removed after it,
/// never the task's work folder (RD-33), under the job's time limit; a limit
/// or a sign-out names the job (RD-40).
enum JobToolRun {
    /// The most bytes of prompt a tool run is started with: every run's
    /// limit (`ProcessToolDriver.promptByteLimit`). A job asks before it
    /// makes its folder or spends its second run: over the limit no tool
    /// starts and no result is sent, so a check ends in `error` after its
    /// two run timeouts.
    static let promptByteLimit = ProcessToolDriver.promptByteLimit

    /// Why the prompt is not run, or nil when it fits.
    static func tooLong(_ prompt: String) -> String? { ProcessToolDriver.tooLong(prompt) }

    /// The run's end, and what its failed attempts paid for: a token run
    /// that failed part way, or stopped at its ceiling, finished requests the
    /// provider billed (FR-077). An answer carries its own spend.
    struct Ran: Sendable {
        let result: Interruption.Result
        let failedSpent: RunSpent
    }

    static func run(
        _ prompt: String, job: UUID, timeLimit: Int, context: FlowContext, isolatedDriver: (any IsolatedToolDriver)? = nil
    ) async throws -> Ran {
        if let reason = tooLong(prompt) { return Ran(result: .failed(.couldNotStart(reason)), failedSpent: .none) }
        // A recommendation, the one job with an isolated driver, runs outside
        // the work root; a check or a draft in `<work root>/jobs/` (RD-33).
        let made = isolatedDriver == nil ? WorkFolder.makeJobFolder(workRoot: context.workRoot)
            : WorkFolder.makeIsolatedFolder("recommendation", root: context.isolatedRoot)
        guard let folder = made else {
            return Ran(result: .failed(.couldNotStart("no folder for the job's run")), failedSpent: .none)
        }
        defer { WorkFolder.removeJobFolder(folder) }
        let driver = context.driver
        let request = ToolRunRequest(
            prompt: prompt, folder: folder, purpose: .check, timeLimitSeconds: timeLimit, seatModel: true)
        let paid = SpentTally()
        let interruption = isolatedDriver == nil ? context.interruption : context.interruption.withoutInPlaceRetries
        let result = try await interruption.run(for: .job(job)) {
            let run: ToolRun
            if let isolatedDriver {
                run = try await isolatedDriver.executeIsolated(request)
            } else {
                run = try await driver.execute(request)
            }
            if case .failed = run { paid.add(driver.spent(by: run)) }
            return run
        }
        return Ran(result: result, failedSpent: paid.total)
    }

    /// Reports, with `report_cost` on the job's task, what a check or a draft
    /// paid for when it sends no result, the one report it would have carried
    /// it in (FR-077); with `run_ceiling_reached` when its run stopped at the
    /// ceiling, so that the server holds the task with `budget`. Nothing is
    /// sent when nothing was spent, except when a recommendation's observed tokens
    /// must be bound to its claimed job even at zero spend (FR-139).
    static func reportUnsent(
        _ paid: RunSpent, ceilingReached: Bool, taskID: UUID, job: UUID, context: FlowContext, bindToJob: Bool = false
    ) async throws {
        guard paid.spend > 0 || ceilingReached || (bindToJob && paid.tokens > 0) else { return }
        let api = context.api
        let cost = ReportCostRequest(tokens: paid.tokens, spend: paid.spend, runCeilingReached: ceilingReached,
                                     jobID: bindToJob ? job : nil)
        switch try await context.command("report_cost", { try await api.reportCost(taskID: taskID, cost, key: $0) }) {
        case .completed: context.log.info("job \(job.contractString): reported the spend of a run with no result")
        case .refused, .failed:
            context.log.warning("job \(job.contractString): the spend of a run with no result was not accepted")
        }
    }
}

/// What a job's failed tool attempts paid for, added up across the
/// interruption's attempts.
final class SpentTally: @unchecked Sendable {
    private let lock = NSLock()
    private var spent = RunSpent.none

    func add(_ more: RunSpent) { lock.withLock { spent = spent.adding(more) } }
    var total: RunSpent { lock.withLock { spent } }
}
