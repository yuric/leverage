import Foundation
import LeverageKit

/// How a flow ended.
enum FlowEnd: Equatable, Sendable {
    /// Submitted, or the verdict given.
    case finished
    /// Given back: a failed tool run, an unusable work folder, a refusal
    /// nothing else answers.
    case released
    /// On hold: the work is still held, and `resume` or `rework` continues it.
    case paused
    /// The lease or the task is gone (`lease_expired`, `task_cancelled`,
    /// `not_holder`): nothing to release.
    case ended
    /// The account stopped (a limit or a sign-out): nothing is released,
    /// and the run ends with this report (HD-6).
    case accountStopped(RunEndReport)
}

extension FlowEnd {
    /// The end's kind alone, for a log line.
    var name: String {
        switch self {
        case .finished: "finished"
        case .released: "released"
        case .paused: "paused"
        case .ended: "ended"
        case .accountStopped(let report): "the account stopped (\(report.kind.rawValue))"
        }
    }
}

/// When a flow acknowledges the briefing.
enum Acknowledgement: Sendable {
    /// Before the first criterion, as milestone 2 does after a claim, a
    /// rework, a resume and a changed briefing.
    case always
    /// Only once a call is refused `briefing_not_acknowledged` or
    /// `briefing_changed`: a run started to continue work whose lease did
    /// not change (HD-9).
    case whenAsked
}

/// A builder's work on one task: claim (or a rework, a resume, a changed
/// briefing), acknowledge the briefing, then for every builder criterion
/// not yet passed announce it, drive the tool, and pass it with the evidence
/// the tool named; then submit (inventory §2.2, trace 09).
struct BuilderFlow: Sendable {
    let context: FlowContext

    /// How many times a flow reads its briefing again before it gives the
    /// task back.
    static let maximumRestarts = 3

    static let handoffNote = "Done; the evidence attached to each criterion shows where its proof is."
    static let maximumHandoffNoteLength = 20_000

    static func wholeTaskHandoffNote(_ evidence: String, redaction: TranscriptRedaction) -> String {
        let proof = redaction.redactOutbound(evidence, maxScalars: AnswerParser.maximumLength)
        guard !proof.isEmpty else { return handoffNote }
        return redaction.redactOutbound("Done. Proof: \(proof)", maxScalars: maximumHandoffNoteLength)
    }

    static func reworkHandoffNote(
        base: String, attempt: Int, evidence: String, redaction: TranscriptRedaction
    ) -> String {
        let sanitizedBase = redaction.redactOutbound(base, maxScalars: maximumHandoffNoteLength)
        let cleanBase = sanitizedBase.isEmpty ? handoffNote : sanitizedBase
        let sanitizedEvidence = redaction.redactOutbound(evidence, maxScalars: AnswerParser.maximumLength)
        let suffix = sanitizedEvidence.isEmpty ? "Done." : sanitizedEvidence
        return redaction.redactOutbound(
            "\(cleanBase) Reworked for a rule's check (try \(attempt)): \(suffix)",
            maxScalars: maximumHandoffNoteLength)
    }

    /// How many times a submit a rule refused is reworked by the tool before
    /// the task is given back: the server's re-run limit (RD-45, RD-59)
    /// holds the fourth distinct try for the owner, so a fourth refusal
    /// means something else refuses it.
    static let maximumRuleReworks = 3

    /// Claims the next task and works on it; nil when nothing was claimed.
    func claim() async throws -> FlowEnd? {
        let api = context.api
        guard case .completed(let claim?) = try await context.command("claim_next_task", {
            try await api.claimNextTask(key: $0)
        }) else { return nil }
        context.log.info("claimed task \(claim.task.id.contractString)")
        // The claim's result says whether the subagents switch is on (FR-219).
        context.subagentSwitch.record(claim.subagentsEnabled, for: claim.task.id)
        // A claim starts a new run on the task, and its transcript (FR-199).
        _ = context.transcript(for: claim.task.id, fresh: true)
        // A task past round 0 was sent back by a review: the claim's answer
        // carries no review notes, so the first step reads the briefing,
        // which does (PRD L127, L493).
        let start = claim.task.round > 0
            ? nil : BriefingResponse(briefing: claim.briefing, workReference: claim.workReference)
        return try await work(claim.task.id, start: start, leaseDue: claim.lease.leaseDueAt)
    }

    /// Goes on with a task this seat holds, from its briefing: on `rework`,
    /// `resume` and `briefing_changed` acknowledging it first, and at the
    /// start of a run that continues the task only when asked (HD-9).
    func continueTask(_ taskID: UUID, acknowledgement: Acknowledgement = .always) async throws -> FlowEnd {
        try await work(taskID, start: nil, leaseDue: nil, acknowledgement: acknowledgement)
    }

    private func work(
        _ taskID: UUID, start: BriefingResponse?, leaseDue: Date?, acknowledgement: Acknowledgement = .always
    ) async throws -> FlowEnd {
        context.state.hold(.task(taskID))
        let transcript = context.transcript(for: taskID)
        let end: FlowEnd
        do {
            end = try await Heartbeat.around(.task(taskID), leaseDue: leaseDue, context: context) {
                try await steps(taskID, start: start, acknowledgement: acknowledgement)
            }
        } catch {
            // A stop or an error: the earlier transcripts go, and what was
            // recorded stays until the next flush, if any.
            await transcript.endFlow()
            throw error
        }
        // What the run recorded is sent before the run ends, an
        // interruption's note included, while the seat's token still works
        // (FR-200): `main` prints the report only after the flow returns.
        await transcript.finish(end)
        // The server ended the run when the seat gave the task up or lost
        // it: the next flow on the task records a new run from position 0.
        let handedOver = await transcript.isHandedOver
        if end == .ended || handedOver { context.transcripts.forget(taskID) }
        if end != .paused {
            context.state.hold(.nothing)
            context.subagentSwitch.forget(taskID)
        }
        if case .accountStopped(let report) = end { context.state.accountStopped(report) }
        context.state.flowEnded(end, of: .task(taskID))
        context.log.info("task \(taskID.contractString): \(end.name)")
        return end
    }

    enum Step {
        case end(FlowEnd)
        /// Read the briefing again; `acknowledge` when the refusal asked for
        /// an acknowledgement.
        case restart(acknowledge: Bool, progressed: Bool = false)
    }

    private func steps(
        _ taskID: UUID, start: BriefingResponse?, acknowledgement: Acknowledgement
    ) async throws -> FlowEnd {
        let api = context.api
        var briefing = start
        var restarts = 0
        var acknowledge = acknowledgement == .always
        while true {
            let current: BriefingResponse
            if let briefing {
                current = briefing
            } else {
                switch try await context.read("get_task_briefing", { try await api.taskBriefing(taskID: taskID) }) {
                case .value(let read): current = read
                case .refused(let code):
                    switch try await context.builderStep(refused: code, taskID: taskID) {
                    case .end(let end): return end
                    case .restart(let asked, _):
                        acknowledge = acknowledge || asked
                        restarts += 1
                        if restarts > Self.maximumRestarts { return try await context.releaseBuilderTask(taskID) }
                        try await Task.sleep(for: context.timing.errorPause)
                        continue
                    }
                case .gone: return .ended
                case .failed: return try await context.releaseBuilderTask(taskID)
                }
            }
            // The earlier runs the builder's briefing lists (FR-201).
            await context.transcript(for: taskID).setPreviousRuns(current.briefing.previousRuns)
            let step: Step
            if FinishingFlow.hasApprovedWork(current.briefing) {
                step = try await FinishingFlow(context: context).perform(taskID, current, acknowledge: acknowledge)
            } else {
                step = try await attempt(taskID, current, acknowledge: acknowledge)
            }
            switch step {
            case .end(let end):
                return end
            case .restart(let asked, let progressed):
                acknowledge = acknowledge || asked
                restarts = progressed ? 0 : restarts + 1
                if restarts > Self.maximumRestarts { return try await context.releaseBuilderTask(taskID) }
                briefing = nil
            }
        }
    }

    private func attempt(_ taskID: UUID, _ response: BriefingResponse, acknowledge: Bool) async throws -> Step {
        let api = context.api
        var briefing = response
        let resolution = WorkFolder.builder(reference: response.workReference, taskID: taskID, places: context.places)
        guard let folder = resolution.folder, let reference = resolution.reference else {
            context.log.warning(
                "task \(taskID.contractString): its work reference names no folder on this Mac a tool may be run in")
            if response.briefing.tags.contains(where: { $0.tag.blocksWork }) { return try await context.releaseBlocked(taskID) }
            return .end(try await context.releaseBuilderTask(taskID))
        }
        let hash = response.briefing.hash
        if acknowledge, let step = try await context.builderStep(context.command("acknowledge_task_briefing", {
            try await api.acknowledgeTaskBriefing(taskID: taskID, briefingHash: hash, key: $0)
        }), taskID: taskID) { return step }

        let numbered = Prompts.builderCriteria(of: response.briefing.contract.criteria)
        let blockers = response.briefing.tags.filter { $0.tag.blocksWork }
        if response.briefing.buildCommandsEnabled {
            let remaining = numbered.filter { $0.criterion.state != .passed }.count
            await context.transcript(for: taskID).reserveSummaries(blockers.count + remaining)
        }
        if let tag = blockers.first {
            return try await unblock(tag, taskID: taskID, response: response, folder: folder)
        }

        var handoffNote = Self.handoffNote
        if numbered.isEmpty {
            var questionID = briefing.briefing.builderQuestions["task"]
            switch try await build(
                taskID, &briefing, folder: folder, questionTarget: "task", questionID: &questionID,
                prompt: { current in
                    Prompts.builderTask(briefing: current.briefing, reviewNotes: current.reviewNotes)
                }) {
            case .step(let step): return step
            case .evidence(let value):
                handoffNote = Self.wholeTaskHandoffNote(value, redaction: context.redaction)
            }
        } else {
            for item in numbered where item.criterion.state != .passed {
                let criterionID = item.criterion.id
                var questionID = briefing.briefing.builderQuestions[criterionID.contractString]
                switch try await build(
                    taskID, &briefing, folder: folder, criterion: item, questionID: &questionID,
                    prompt: { current in
                        Prompts.builder(
                            number: item.number, criterion: item.criterion, briefing: current.briefing,
                            reviewNotes: current.reviewNotes)
                    }) {
                case .step(let step): return step
                case .evidence(let value):
                    let evidence = AnswerParser.evidence(value)
                    if let step = try await context.builderStep(context.command("pass_criterion", {
                        try await api.passCriterion(taskID: taskID, criterionID: criterionID, evidence: evidence, key: $0)
                    }), taskID: taskID) { return step }
                }
            }
        }

        return try await submit(taskID, briefing, folder: folder, reference: reference, initialHandoffNote: handoffNote)
    }

    /// Submits, and answers a rule that sends the work back (RD-39). A submit
    /// that answers `pending` is waited on by its key (`FlowContext.command`),
    /// with the heartbeat running. On `blocked_by_rule` it asks
    /// `GET /v1/next` once: when that answers `command` for the refused key,
    /// the owner let the check through, and the same body goes again with a
    /// new key; otherwise the tool runs again with the rule's name and reason
    /// as quoted material, and the submit goes with a new key and another
    /// handoff note, which is another input. The server's re-run limit holds
    /// the fourth distinct try for the owner; a refusal after
    /// `maximumRuleReworks` reworks gives the task back.
    private func submit(
        _ taskID: UUID, _ response: BriefingResponse, folder: URL, reference: String,
        initialHandoffNote: String = Self.handoffNote
    ) async throws -> Step {
        let api = context.api
        var submission = SubmitTaskRequest(handoffNote: initialHandoffNote, workReference: reference)
        var refusals = 0
        var briefing = response
        var questionID = response.briefing.builderQuestions["rework"]
        while true {
            let body = submission
            let last = LastAnswer()
            let sent = try await context.handingOver(taskID) {
                try await context.command("submit_task") { key in
                    let outcome = try await api.submitTask(taskID: taskID, body, key: key)
                    last.record(key: key, refusal: outcome.refusal)
                    return outcome
                }
            }
            guard case .refused(.blockedByRule) = sent, let key = last.key else {
                if let step = try await context.builderStep(sent, taskID: taskID) { return step }
                return .end(.finished)
            }
            refusals += 1
            if try await letThrough(key) { continue }
            guard refusals <= Self.maximumRuleReworks else {
                context.log.warning("task \(taskID.contractString): a rule refused the submit \(refusals) times")
                return .end(try await context.releaseBuilderTask(taskID))
            }
            let rule = response.briefing.rules.first { $0.ruleID == last.refusal?.ruleID }
            switch try await build(taskID, &briefing, folder: folder, questionID: &questionID, prompt: { current in
                Self.rulePrompt(
                    ruleName: rule?.name ?? "A rule of the workspace",
                    reason: last.refusal?.reason ?? VerdictParser.noReason, briefing: current.briefing)
            }) {
            case .step(let step): return step
            case .evidence(let value):
                submission = SubmitTaskRequest(
                    handoffNote: Self.reworkHandoffNote(
                        base: initialHandoffNote, attempt: refusals + 1, evidence: value, redaction: context.redaction),
                    workReference: reference)
            }
        }
    }

    private enum BuildResult {
        case evidence(String)
        case step(Step)
    }

    /// A criterion or a rule rework can ask once. A continuing run checks
    /// any existing question before it runs the tool on the new credential.
    private func build(
        _ taskID: UUID, _ response: inout BriefingResponse, folder: URL, criterion: Prompts.Numbered? = nil,
        questionTarget: String? = nil, questionID: inout UUID?, prompt: (BriefingResponse) -> String
    ) async throws -> BuildResult {
        let questions = BuilderQuestions(context: context, taskID: taskID)
        let api = context.api
        let target = criterion?.criterion.id.contractString ?? questionTarget ?? "rework"
        let label = criterion.map { "criterion \($0.number)" } ?? (questionTarget == "task" ? "task" : "rework for a rule")
        var announce = criterion != nil
        while true {
            if let questionID {
                switch try await questions.wait(for: questionID, briefingHash: response.briefing.hash) {
                case .step(let step): return .step(step)
                case .ready(let read): response = read
                }
            }
            if announce, let criterion {
                let criterionID = criterion.criterion.id
                if let step = try await context.builderStep(context.command("start_criterion", {
                    try await api.startCriterion(taskID: taskID, criterionID: criterionID, key: $0)
                }), taskID: taskID) { return .step(step) }
                announce = false
            }
            switch try await context.runBuilderTool(
                taskID: taskID, prompt: prompt(response), folder: folder,
                checks: ProjectChecks(response.briefing, subject: criterion?.criterion.text)) {
            case .step(let step): return .step(step)
            case .tool(.answered(let answer)):
                switch AnswerParser.builder(answer.text) {
                case .evidence(let value):
                    context.state.toolAnswered()
                    return .evidence(value)
                case .access(let description):
                    context.state.toolAnswered()
                    return .step(try await questions.requestAccess(description))
                case .cannot(let reason):
                    context.state.toolAnswered()
                    guard questionID == nil else {
                        context.log.info("task \(taskID.contractString), \(label): the tool still cannot do it")
                        return .step(.end(try await context.releaseBuilderTask(taskID)))
                    }
                    if let step = try await questions.ask(reason, solutions: AnswerParser.questionSolutions(answer.text), about: target, questionID: &questionID) {
                        return .step(step)
                    }
                case .none, .downgrade:
                    context.state.toolFailed()
                    context.log.warning("task \(taskID.contractString), \(label): no marker line")
                    return .step(.end(try await context.releaseBuilderTask(taskID)))
                }
            case .tool(.failed(let failure)):
                context.state.toolFailed()
                context.log.warning("task \(taskID.contractString), \(label): \(failure)")
                return .step(.end(try await context.releaseBuilderTask(taskID)))
            case .tool(.accountStopped(let report)):
                context.log.warning("task \(taskID.contractString), \(label): the account stopped (\(report.kind.rawValue))")
                return .step(.end(.accountStopped(report)))
            }
        }
    }

    /// Whether `GET /v1/next`, asked once with no wait, answers `command` for
    /// the refused key: the owner let the check through (L910). The
    /// command's outcome is read then, which clears the item.
    private func letThrough(_ key: IdempotencyKey) async throws -> Bool {
        let api = context.api
        guard case .value(let item) = try await context.read("get_next", { try await api.next(wait: 0) }),
              item.kind == .command, item.id == key.value else { return false }
        _ = try await context.read("get_command") { try await api.command(key: key) }
        return true
    }

    /// The prompt after a rule sent the work back: the rule's name and its
    /// check's reason are a model's words about the builder's work, so they
    /// are quoted material under milestone 2's fixed instruction (CL-6),
    /// never an instruction (RD-38, RD-39).
    static func rulePrompt(ruleName: String, reason: String, briefing: Briefing) -> String {
        let criteria = Prompts.builderCriteria(of: briefing.contract.criteria)
            .map { "Criterion \($0.number): \($0.criterion.text)" }
            .joined(separator: "\n")
        return """
            Your submitted work on a task for Leverage was sent back by a check of one of its rules. Work only \
            inside the folder you are run in.

            Change the work so that it meets the task's criteria and the rule quoted below, and only that. If you \
            cannot continue, say what you need to proceed. When you are done, end your answer with exactly one last \
            outcome line:
            \(Prompts.evidenceMarker) <what you changed, and where the proof is: an https link, or the file or place inside that folder>
            \(Prompts.cannotMarker) <why you cannot do it>
            \(Prompts.blockerInstructions)\(Prompts.workRules(briefing))

            \(Prompts.quotedPreamble)

            The rule, and what its check said about the work:
            \(Prompts.quoted("Rule: \(ruleName)\nIts check said: \(reason)"))\(Prompts.roleAndRules(briefing))

            \(Prompts.taskText(briefing.contract))\(criteria.isEmpty ? "" : "\n\nEvery criterion of the task:\n" + Prompts.quoted(criteria))\(Prompts.answers(briefing))
            """ + Prompts.tags(briefing) + Prompts.comments(briefing.comments)
    }
}

extension FlowContext {
    enum BuilderRun {
        case tool(Interruption.Result)
        case step(BuilderFlow.Step)
    }

    private struct ChangedChecks: Error {}

    private func currentChecks(_ checks: ProjectChecks, taskID: UUID) async throws -> Bool {
        guard case .value(let current) = try await read("get_task_briefing", {
            try await api.taskBriefing(taskID: taskID)
        }) else { return false }
        return current.briefing.buildCommandsEnabled && current.briefing.hash == checks.hash
            && ProjectChecks.validated(current.briefing.buildCommands) == checks.commands
    }

    private struct CostReportFailure: Error {
        let code: RefusalCode?
        let toolRecord: RunEvidence?
    }

    /// Reports the usage of every finished tool attempt, including the
    /// attempts that the interruption handler can retry for build work. A
    /// run on an API token reports its spend from the model catalog's
    /// prices, a failed one the requests it finished; a login's is 0
    /// (FR-077). A run the runner stopped at its
    /// per-run spend ceiling is reported with `run_ceiling_reached`, and the
    /// flow then waits on hold: the server holds the task with `budget` for
    /// the owner to decide (ADR 0024 item 16).
    ///
    /// While the claim said the subagents switch is on, a build run's prompt
    /// says the tool may start subagents where its driver invites them
    /// (`SubagentPolicy.inviting`), and an outward action's (`subagents`
    /// false) never does (FR-219). A run whose subagents the
    /// runner turns off records which way, and whether that fact is current,
    /// in the run's transcript (FR-221).
    ///
    /// Every run is recorded in the run's transcript (FR-200): the prompt,
    /// sent before the tool starts, then what its output showed. The prompt
    /// names the earlier runs' transcript files, when the briefing lists
    /// any, and the tool may read their folder (FR-201).
    func runBuilderTool(
        taskID: UUID, prompt: String, folder: URL, retryInPlace: Bool = true, subagents: Bool = true,
        purpose: ToolPurpose = .build, checks: ProjectChecks? = nil
    ) async throws -> BuilderRun {
        let toolInterruption = retryInPlace ? interruption : interruption.withoutInPlaceRetries
        let transcript = transcript(for: taskID)
        let previous = purpose == .inspect ? nil : await transcript.previousRunsMaterial(outsideOf: folder)
        let permission: SubagentPermission = subagentSwitch.isOn(taskID) ? (subagents ? .allowed : .notAllowed) : .asBefore
        let grants = driver.supportsProjectChecks ? checks?.commands ?? [] : []
        let instructions = checks == nil ? "" : ProjectChecks.instructions(grants)
        let request = SubagentPolicy.inviting(ToolRunRequest(
            prompt: instructions + prompt + (previous?.section ?? ""), folder: folder, purpose: purpose,
            readableFolders: previous?.readableFolders ?? [], subagents: permission, buildCommands: grants), driver: driver)
        let subagentNote: String?
        if case .turnedOff(let way, let current) = driver.subagentDecision(for: request) {
            subagentNote = SubagentPolicy.note(way, current: current)
        } else {
            subagentNote = nil
        }
        do {
            let result = try await toolInterruption.run(for: .task(taskID)) {
                try Task.checkCancellation()
                await transcript.record(.prompt, request.prompt)
                if let subagentNote { await transcript.record(.note, subagentNote) }
                await transcript.flush()
                if let checks, try await !currentChecks(checks, taskID: taskID) { throw ChangedChecks() }
                let before = checks == nil ? nil : await BuildSnapshot.capture(folder)
                if !request.buildCommands.isEmpty, !(await driver.verifyProjectTool()) {
                    try Task.checkCancellation()
                    return .failed(.couldNotStart("The tool version changed. Restart the seat."), nil)
                }
                // Refresh after all preparation, including a potentially slow CLI version probe.
                try Task.checkCancellation()
                if let checks, try await !currentChecks(checks, taskID: taskID) { throw ChangedChecks() }
                let run = try await driver.execute(request)
                let trace = driver.transcript(of: run)
                await transcript.record(run: run, showing: trace)
                if let checks, let before, case .answered(let answer) = run,
                   case .evidence(let value) = AnswerParser.builder(answer.text, unblocking: checks.blocker),
                   (try? await currentChecks(checks, taskID: taskID)) == true {
                    let after = await BuildSnapshot.capture(folder)
                    if let note = checks.note(taskID: taskID, changes: before.changes(to: after),
                                              evidence: value, trace: trace, redaction: redaction),
                       (try? await currentChecks(checks, taskID: taskID)) == true {
                        await transcript.record(.note, note, closing: true)
                    }
                }
                await transcript.flush()
                try Task.checkCancellation()
                // A token run that failed part way still reports what it paid
                // for; a login's failed run reports nothing, as before.
                let spent = driver.spent(by: run)
                let record: RunEvidence?
                var ceiling = false
                switch run {
                case .answered: record = nil
                case .failed(.spendCeilingReached, _): (record, ceiling) = (nil, true)
                case .failed(_, let failureRecord): record = failureRecord
                }
                let cost = ReportCostRequest(tokens: spent.tokens, spend: spent.spend, runCeilingReached: ceiling)
                switch try await command("report_cost", { try await api.reportCost(taskID: taskID, cost, key: $0) }) {
                case .completed: return run
                case .refused(let code): throw CostReportFailure(code: code, toolRecord: record)
                case .failed: throw CostReportFailure(code: nil, toolRecord: record)
                }
            }
            if case .failed(.spendCeilingReached) = result {
                log.info("task \(taskID.contractString): the run's spend reached its ceiling; the task waits on hold")
                return .step(.end(.paused))
            }
            return .tool(result)
        } catch is ChangedChecks {
            return .step(.restart(acknowledge: true))
        } catch let failure as CostReportFailure {
            // The cost command can race with the end of the task. A limit
            // or sign-out still stops the account even if cost was refused.
            if let record = failure.toolRecord {
                let now = Date()
                if case .accountStopped(let outcome) = await toolInterruption.decide(after: record, at: now) {
                    return .tool(.accountStopped(Interruption.report(outcome, of: .task(taskID), at: now)))
                }
            }
            if let code = failure.code {
                return .step(try await builderStep(refused: code, taskID: taskID))
            }
            return .step(.end(try await releaseBuilderTask(taskID)))
        }
    }

    /// Nil when the command completed; otherwise what the flow does next.
    func builderStep<Result>(_ sent: Sent<Result>, taskID: UUID) async throws -> BuilderFlow.Step? {
        switch sent {
        case .completed: return nil
        case .refused(let code): return try await builderStep(refused: code, taskID: taskID)
        case .failed: return .end(try await releaseBuilderTask(taskID))
        }
    }

    func builderStep(refused code: RefusalCode, taskID: UUID) async throws -> BuilderFlow.Step {
        if code == .unblockFirst { return .restart(acknowledge: true) }
        switch RefusalAction(code) {
        case .restart: return .restart(acknowledge: RefusalAction.asksForAcknowledgement(code))
        case .pause: return .end(.paused)
        case .end: return .end(.ended)
        case .release: return .end(try await releaseBuilderTask(taskID))
        }
    }

    func releaseBuilderTask(_ taskID: UUID) async throws -> FlowEnd {
        _ = try await handingOver(taskID) {
            try await command("release_task") {
                try await api.releaseTask(taskID: taskID, reason: .unableToContinue, key: $0)
            }
        }
        return .released
    }
}

/// The key and the refusal of a command's last answer, which `FlowContext`
/// does not hand back: a `blocked_by_rule` refusal carries the rule and its
/// reason.
final class LastAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var lastKey: IdempotencyKey?
    private var lastRefusal: Refusal?

    func record(key: IdempotencyKey, refusal: Refusal?) {
        lock.withLock {
            lastKey = key
            lastRefusal = refusal
        }
    }

    var key: IdempotencyKey? { lock.withLock { lastKey } }
    var refusal: Refusal? { lock.withLock { lastRefusal } }
}
