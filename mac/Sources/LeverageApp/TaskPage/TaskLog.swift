import Foundation
import LeverageKit

/// One line of a task's log: a plain sentence, with the time it happened.
struct LogEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let seq: Int
    let at: Date
    let text: String
    /// The run an interruption event ended, when the task page has it (FR-204).
    var run: TaskRun? = nil
}

/// Plain event sentences shared by the task page and Activity, in log order.
/// Names and criterion text come from the reads supplied by the caller.
enum TaskLog {
    static func entries(
        events: [EventRecord], names: [LogName], criteria: [Criterion], recoveryTimes: [RecoveryTime] = [],
        accounts: [UUID: String] = [:], ruleChecks: [RuleCheckRow] = [], clock: ResetClock = .system,
        runs: [TaskRun] = []
    ) -> [LogEntry] {
        let seats = Dictionary(
            names.filter { $0.kind == .seat }.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var credentials = Dictionary(
            names.filter { $0.kind == .credential }.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        credentials.merge(accounts) { _, read in read }
        let words = Dictionary(criteria.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        let ordered = events.sorted { $0.seq < $1.seq }
        let context = Context(
            seats: seats, credentials: credentials, criteria: words,
            events: Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
            recoveryTimes: recoveryTimes, clock: clock, returnedWhileHeld: returnedWhileHeld(ordered),
            ruleNames: Dictionary(ruleChecks.map { ($0.ruleID, $0.ruleName) }, uniquingKeysWith: { first, _ in first }),
            checks: Dictionary(ruleChecks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
            jobKinds: jobKinds(ordered))
        let interrupted = Dictionary(
            runs.compactMap { run in run.interruptionEventID.map { ($0, run) } }, uniquingKeysWith: { first, _ in first })
        return ordered.map { event in
            let ended = event.type == .credentialLimitReached || event.type == .credentialSignedOut
            return LogEntry(
                id: event.id, seq: event.seq, at: event.at, text: sentence(for: event, in: context),
                run: ended ? interrupted[event.id] : nil)
        }
    }

    /// The `task.returned` events written while an agent held the task: a
    /// builder from its claim (or a fresh lease) until it let the task go,
    /// submitted it or lost it; a reviewer from the review's start until its
    /// verdict or its release. Only these stopped an agent: Ready has no
    /// holder, nor does a review no reviewer has taken.
    private static func returnedWhileHeld(_ ordered: [EventRecord]) -> Set<UUID> {
        var building: Set<UUID> = []
        var reviewing: Set<UUID> = []
        var held: Set<UUID> = []
        for event in ordered {
            guard let taskID = event.taskID else { continue }
            switch event.type {
            case .taskClaimed: building.insert(taskID)
            case .taskSubmitted, .taskReleased, .taskLeaseExpired, .taskDone, .taskCancelled: building.remove(taskID)
            case .reviewStarted: reviewing.insert(taskID)
            case .reviewReleased, .reviewLeaseExpired, .reviewPassed, .reviewFailed: reviewing.remove(taskID)
            case .taskReturned:
                if building.contains(taskID) || reviewing.contains(taskID) { held.insert(event.id) }
                building.remove(taskID)
                reviewing.remove(taskID)
            default: break
            }
            if case .string = event.payload["lease_seat_id"] { building.insert(taskID) }
        }
        return held
    }

    /// What each job was queued for, from its `job.queued`: the later events of a job do not say.
    private static func jobKinds(_ ordered: [EventRecord]) -> [UUID: JobKind] {
        var kinds: [UUID: JobKind] = [:]
        for event in ordered where event.type == .jobQueued {
            guard let id = event.subjectID, let kind = event.payload["kind"]?.stringValue.flatMap(JobKind.init(rawValue:))
            else { continue }
            kinds[id] = kind
        }
        return kinds
    }

    private struct Context {
        let seats: [UUID: String]
        let credentials: [UUID: String]
        let criteria: [UUID: String]
        let events: [UUID: EventRecord]
        let recoveryTimes: [RecoveryTime]
        let clock: ResetClock
        let returnedWhileHeld: Set<UUID>
        let ruleNames: [UUID: String]
        let checks: [UUID: RuleCheckRow]
        let jobKinds: [UUID: JobKind]

        /// The rule a check event is about: the one it names, else the one of the check row it is about.
        func rule(_ event: EventRecord) -> String {
            if let id = uuid(event, "rule_id"), let name = ruleNames[id] { return name }
            if event.subjectKind == .ruleCheck, let id = event.subjectID, let row = checks[id] { return row.ruleName }
            return TaskPageCopy.aCheck.text
        }

        /// Whether the action an event is about is a Deploy a live app: only
        /// one has a build asked for (FR-174).
        func isDeploy(_ event: EventRecord) -> Bool {
            guard let id = event.subjectID else { return false }
            return events.values.contains { $0.type == .actionBuildRequested && $0.subjectID == id }
        }

        /// What the job of this event was queued for.
        func jobKind(_ event: EventRecord) -> JobKind? {
            if event.type == .jobQueued { return event.payload["kind"]?.stringValue.flatMap(JobKind.init(rawValue:)) }
            return event.subjectID.flatMap { jobKinds[$0] }
        }

        func agent(_ event: EventRecord) -> String {
            guard event.actorKind == .seat, let id = event.actorID, let name = seats[id] else {
                return TaskPageCopy.anAgent.text
            }
            return name
        }

        /// The agent a payload or a subject names, or "An agent".
        func agent(named id: UUID?) -> String {
            id.flatMap { seats[$0] } ?? TaskPageCopy.anAgent.text
        }

        /// The owner is the actor of the release, but the builder was the
        /// actor of the claim or the agent named in a later grant.
        func agentGivingBackTask(_ event: EventRecord) -> String {
            if let cause = event.causeID.flatMap({ events[$0] }), cause.subjectKind == .seat,
               let seat = cause.subjectID {
                return agent(named: seat)
            }
            let grant = events.values.filter { previous in
                guard previous.taskID == event.taskID, previous.seq < event.seq else { return false }
                switch previous.type {
                case .taskClaimed, .taskReleased, .taskLeaseExpired, .taskSubmitted: return true
                default: return uuid(previous, "lease_seat_id") != nil
                }
            }.max { $0.seq < $1.seq }
            guard let grant else { return TaskPageCopy.anAgent.text }
            let holder = grant.type == .taskClaimed
                ? uuid(grant, "seat_id") ?? grant.actorID : uuid(grant, "lease_seat_id")
            return agent(named: holder)
        }

        /// The account with this id as the owner knows it, or "an account".
        func account(_ id: UUID?) -> String {
            id.flatMap { credentials[$0] } ?? BoardCopy.anAccount.text
        }

        func uuid(_ event: EventRecord, _ key: String) -> UUID? {
            event.payload[key]?.stringValue.flatMap(UUID.init(uuidString:))
        }

        func credentialID(_ event: EventRecord) -> UUID? {
            event.subjectKind == .credential ? event.subjectID : uuid(event, "credential_id")
        }

        func criterionID(_ event: EventRecord) -> UUID? {
            if event.subjectKind == .criterion { return event.subjectID }
            return event.payload["criterion_id"]?.stringValue.flatMap(UUID.init(uuidString:))
        }

        /// The criterion's words in quotes, or "a part of the task".
        func criterion(_ event: EventRecord) -> String {
            guard let id = criterionID(event), let text = criteria[id] else { return TaskPageCopy.aPartOfTheTask.text }
            return "“\(text)”"
        }

        func failedCriteria(_ event: EventRecord) -> [String] {
            (event.payload["failed_criterion_ids"]?.arrayValue ?? [])
                .compactMap { $0.stringValue.flatMap(UUID.init(uuidString:)) }
                .compactMap { criteria[$0] }
                .map { "“\($0)”" }
        }

        /// The recovery time that starts at this interruption: the same kind,
        /// account and review, and the same moment.
        func recovery(for event: EventRecord) -> RecoveryTime? {
            let kind: RecoveryKind = event.type == .credentialLimitReached ? .limit : .signedOut
            let review = uuid(event, "review_id")
            return recoveryTimes.first {
                $0.kind == kind && $0.credentialID == credentialID(event) && $0.reviewID == review
                    && abs($0.startedAt.timeIntervalSince(event.effectiveAt)) < 1
            }
        }
    }

    /// The event's sentence, with what the task waits for after it (a wait
    /// cause the event carries) and how long the work was stopped (an
    /// interruption that ended).
    private static func sentence(for event: EventRecord, in context: Context) -> String {
        var text = baseSentence(for: event, in: context)
        if event.payload["wait_cause"]?.stringValue == "credential_limit" {
            text += " " + TaskPageCopy.logWaitsForAccount.text
        }
        if event.type == .credentialLimitReached || event.type == .credentialSignedOut,
            let recovery = context.recovery(for: event)
        {
            text += " " + recoveryWords(recovery)
        }
        return text
    }

    private static func recoveryWords(_ recovery: RecoveryTime) -> String {
        switch recovery.endedBy {
        case .handoff: return TaskPageCopy.backAtWorkAtOnce.text
        case .seatEvent:
            guard let seconds = recovery.seconds else { return TaskPageCopy.backAtWork.filled(["duration": "a while"]) }
            if seconds == 0 { return TaskPageCopy.backAtWorkAtOnce.text }
            return TaskPageCopy.backAtWork.filled(["duration": DurationWords.text(seconds: seconds)])
        case .notRecovered: return TaskPageCopy.endedBeforeBackAtWork.text
        case nil: return TaskPageCopy.notBackAtWork.text
        }
    }

    private static func resetTime(_ event: EventRecord, _ context: Context) -> String? {
        guard let text = event.payload["reset_at"]?.stringValue, let date = parse(text) else { return nil }
        return ResetTime.text(for: date, clock: context.clock)
    }

    private static func parse(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return plain.date(from: text) ?? fractional.date(from: text)
    }

    private static func limitSentence(_ event: EventRecord, _ context: Context) -> String {
        let account = capitalised(context.account(context.credentialID(event)))
        var text: String
        switch event.payload["window"]?.stringValue.flatMap(LimitWindow.init(rawValue:)) {
        case .fiveHour: text = TaskPageCopy.logLimitReachedIn.filled(["account": account, "window": "five-hour"])
        case .weekly: text = TaskPageCopy.logLimitReachedIn.filled(["account": account, "window": "weekly"])
        case .spend: text = TaskPageCopy.logLimitReachedIn.filled(["account": account, "window": "spending"])
        case .perModel: text = TaskPageCopy.logLimitReachedModel.filled(["account": account])
        case nil: text = TaskPageCopy.logLimitReached.filled(["account": account])
        }
        if let time = resetTime(event, context) { text += " " + TaskPageCopy.logLimitResets.filled(["time": time]) }
        return text
    }

    private static func checkFinishedSentence(_ event: EventRecord, _ context: Context) -> String {
        let rule = ["rule": context.rule(event)]
        let result = event.payload["result"]?.stringValue.flatMap(CheckResult.init(rawValue:))
        let effect = event.payload["effect"]?.stringValue.flatMap(RuleEffect.init(rawValue:))
        switch (result, effect) {
        case (.applied, .refused): return TaskPageCopy.logCheckAppliedRefused.filled(rule)
        case (.applied, .escalated): return TaskPageCopy.logCheckAppliedEscalated.filled(rule)
        case (.applied, .sameBuilder): return TaskPageCopy.logCheckAppliedSameBuilder.filled(rule)
        case (.applied, _): return TaskPageCopy.logCheckApplied.filled(rule)
        case (.passed, _): return TaskPageCopy.logCheckPassed.filled(rule)
        case (.failed, _): return TaskPageCopy.logCheckFailed.filled(rule)
        case (.notApplicable, _): return TaskPageCopy.logCheckNotApplicable.filled(rule)
        case (.error, _): return TaskPageCopy.logCheckError.filled(rule)
        case (.withdrawn, _): return TaskPageCopy.logCheckWithdrawn.filled(rule)
        case (nil, _): return TaskPageCopy.logCheckOther.filled(rule)
        }
    }

    /// "You let it through", followed by the owner's reason from the check's row.
    private static func overriddenSentence(_ event: EventRecord, _ context: Context) -> String {
        let reason = event.subjectID.flatMap { context.checks[$0]?.overrideReason }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return reason.isEmpty ? TaskPageCopy.youLetItThrough.text + "." : TaskPageCopy.youLetItThroughWhy.filled(["reason": reason])
    }

    private static func jobSentence(_ event: EventRecord, _ context: Context) -> String {
        let kind = context.jobKind(event)
        let agent = ["agent": context.agent(event)]
        switch event.type {
        case .jobQueued:
            switch kind {
            case .ruleCheck: return TaskPageCopy.logJobQueuedCheck.text
            case .contractDraft: return TaskPageCopy.logJobQueuedDraft.text
            default: return TaskPageCopy.logJobQueuedOther.text
            }
        case .jobClaimed:
            switch kind {
            case .ruleCheck: return TaskPageCopy.logJobClaimedCheck.filled(agent)
            case .contractDraft: return TaskPageCopy.logJobClaimedDraft.filled(agent)
            default: return TaskPageCopy.logJobClaimedOther.filled(agent)
            }
        case .jobFinished:
            switch kind {
            case .ruleCheck: return TaskPageCopy.logJobFinishedCheck.filled(agent)
            case .contractDraft: return TaskPageCopy.logJobFinishedDraft.filled(agent)
            default: return TaskPageCopy.logJobFinishedOther.filled(agent)
            }
        case .jobTimedOut: return TaskPageCopy.logJobTimedOut.text
        case .jobRequeued: return TaskPageCopy.logJobRequeued.text
        default: return TaskPageCopy.logJobWithdrawn.text
        }
    }

    private static func holdOpenedSentence(_ event: EventRecord, _ context: Context) -> String {
        let account = context.account(context.uuid(event, "credential_id"))
        switch event.payload["reason"]?.stringValue.flatMap(HoldReason.init(rawValue:)) {
        case .roundsExceeded: return TaskPageCopy.logPausedAtLimit.text
        case .credentialLimit: return TaskPageCopy.logWaitingForAccount.filled(["account": account])
        case .credentialSignedOut: return TaskPageCopy.logWaitingForSignIn.filled(["account": account])
        case .ownerHold: return TaskPageCopy.logOwnerPaused.text
        case .seatPaused: return TaskPageCopy.logAgentPaused.text
        case .contractIncomplete: return TaskPageCopy.logHoldContractIncomplete.text
        case .checkError: return TaskPageCopy.logHoldCheckError.text
        case .rerunLimit: return TaskPageCopy.logHoldRerunLimit.text
        case .claimGateFailed: return TaskPageCopy.logHoldClaimGateFailed.text
        case .snapshotFailed: return TaskPageCopy.logHoldSnapshotFailed.text
        case .buildUnavailable: return TaskPageCopy.logHoldBuildUnavailable.text
        case .deployFailed: return TaskPageCopy.logHoldDeployFailed.text
        case .noImageTool: return TaskPageCopy.logHoldNoImageTool.text
        default: return TaskPageCopy.logPaused.text
        }
    }

    private static func holdClosedSentence(_ event: EventRecord, _ context: Context) -> String {
        let account = capitalised(context.account(context.uuid(event, "credential_id")))
        switch event.payload["reason"]?.stringValue.flatMap(HoldReason.init(rawValue:)) {
        case .credentialLimit: return TaskPageCopy.logAccountAvailable.filled(["account": account])
        case .credentialSignedOut: return TaskPageCopy.logAccountSignedInAgain.filled(["account": account])
        case .ownerHold: return TaskPageCopy.logOwnerContinued.text
        case .seatPaused: return TaskPageCopy.logAgentResumed.text
        default: return TaskPageCopy.logNoLongerPaused.text
        }
    }

    private static func inboxOpenedSentence(_ event: EventRecord) -> String {
        let item = event.payload["kind"]?.stringValue.flatMap(NeedsYouItem.init(rawValue:))
        switch item {
        case .accountSignedOut: return TaskPageCopy.logInboxSignedOut.text
        case .limitWithNoResetTime: return TaskPageCopy.logInboxLimit.text
        case .pastRoundLimit: return TaskPageCopy.logInboxPastLimit.text
        case .refusedForEveryAgent: return TaskPageCopy.logInboxEveryAgentTurnedAway.text
        case .checkPastRerunLimit: return TaskPageCopy.logInboxCheckedTooManyTimes.text
        case .checkCouldNotRun: return TaskPageCopy.logInboxCheckCouldNotRun.text
        case .noReviewerEligible: return TaskPageCopy.logInboxNoReviewer.text
        case .orchestratorOffline: return TaskPageCopy.logInboxOrchestratorOffline.text
        case .agentTaskIncomplete: return NeedsYouCopy.agentTaskIncompleteHeading.text + "."
        case .agentTasksAtLimit: return NeedsYouCopy.agentTasksAtLimitHeading.text + "."
        case .agentRestartFailed: return NeedsYouWords.settledHeading(kind: .agentRestartFailed) + "."
        case .reclaimedTaskWaiting: return NeedsYouCopy.reclaimedTaskWaitingHeading.text + "."
        case .noImageTool: return NeedsYouCopy.noImageToolHeading.text + "."
        case .snapshotFailed, .buildUnavailable, .deployFailed, .appChangeFailed:
            return NeedsYouWords.settledHeading(kind: item) + ". " + TaskPageCopy.logInboxOther.text
        default: return TaskPageCopy.logInboxOther.text
        }
    }

    private static func inboxResolvedSentence(_ event: EventRecord) -> String {
        switch event.payload["choice"]?.stringValue.flatMap(InboxChoice.init(rawValue:)) {
        case .allowAnotherRound: return TaskPageCopy.logChoseTryAgain.text
        case .editContract: return TaskPageCopy.logChoseChange.text
        case .completeContract: return TaskPageCopy.logChoseCompleteContract.text
        case .draftContract: return TaskPageCopy.logChoseDraftContract.text
        case .cancel: return TaskPageCopy.logCancelled.text
        case .signInAgain: return TaskPageCopy.logChoseSignIn.text
        case .overrideOnce: return TaskPageCopy.logChoseLetThrough.text
        case .runAgain: return TaskPageCopy.logChoseRunAgain.text
        case .turnRuleOff: return TaskPageCopy.logChoseTurnRuleOff.text
        case .start: return TaskPageCopy.logChoseStart.text
        case .tryAgain: return TaskPageCopy.logChoseTryAgainDeploy.text
        default: return TaskPageCopy.logInboxSettled.text
        }
    }

    private static func reviewReleasedSentence(_ event: EventRecord, _ context: Context, agent: [String: String]) -> String {
        guard let cause = event.causeID.flatMap({ context.events[$0] }) else {
            return TaskPageCopy.logReviewReleased.filled(agent)
        }
        let account = context.account(context.credentialID(cause))
        switch cause.type {
        case .credentialLimitReached: return TaskPageCopy.logReviewStoppedLimit.filled(["account": account])
        case .credentialSignedOut: return TaskPageCopy.logReviewStoppedSignedOut.filled(["account": account])
        default: return TaskPageCopy.logReviewReleased.filled(agent)
        }
    }

    private static func questionAnsweredSentence(_ event: EventRecord, agent: [String: String]) -> String {
        let basis = event.payload["basis"]?.stringValue.flatMap(QuestionBasis.init(rawValue:))
        switch (event.actorKind, basis) {
        case (.owner, _): return TaskPageCopy.logQuestionAnsweredByOwner.text
        case (.seat, .record): return TaskPageCopy.logQuestionAnsweredFromRecord.filled(agent)
        case (.seat, .decision): return TaskPageCopy.logQuestionDecided.filled(agent)
        default: return TaskPageCopy.logQuestionAnswered.text
        }
    }

    private static func baseSentence(for event: EventRecord, in context: Context) -> String {
        let agent = ["agent": context.agent(event)]
        switch event.type {
        case .chatMessagePosted: return TaskPageCopy.logChatMessagePosted.text
        case .chatMessageDeleted: return TaskPageCopy.logChatMessageDeleted.text
        case .mentionCreated: return TaskPageCopy.logMentionCreated.text
        case .mentionStarted: return TaskPageCopy.logMentionStarted.text
        case .mentionAttemptEnded: return TaskPageCopy.logMentionAttemptEnded.text
        case .mentionReplied: return TaskPageCopy.logMentionReplied.text
        case .mentionWithdrawn: return TaskPageCopy.logMentionWithdrawn.text
        case .mentionRearmed: return TaskPageCopy.logMentionRearmed.text
        case .taskOfferedAgain: return TaskPageCopy.logOfferedAfterBlockedRelease.text
        case .taskDelegated: return TaskPageCopy.logTaskDelegated.text
        case .taskDelegationCleared: return TaskPageCopy.logTaskDelegationCleared.text
        case .taskTagAdded: return TaskPageCopy.logTaskTagAdded.text
        case .taskTagChanged: return TaskPageCopy.logTaskTagChanged.text
        case .taskTagResolved: return TaskPageCopy.logTaskTagResolved.text
        case .taskTagRemoved: return TaskPageCopy.logTaskTagRemoved.text
        case .taskLabelsChanged: return TaskPageCopy.logTaskLabelsChanged.text
        case .labelCreated: return TaskPageCopy.logLabelCreated.text
        case .labelChanged: return TaskPageCopy.logLabelChanged.text
        case .labelRemoved: return TaskPageCopy.logLabelRemoved.text
        case .viewSaved: return TaskPageCopy.logViewSaved.text
        case .viewRemoved: return TaskPageCopy.logViewRemoved.text
        case .inboxNoteAdded: return TaskPageCopy.logInboxNoteAdded.text
        case .inboxRevised: return TaskPageCopy.logInboxRevised.text
        case .seatCapabilitiesDeclared: return TaskPageCopy.logSeatCapabilitiesDeclared.text
        case .accessResponseSaved: return TaskPageCopy.logAccessResponseSaved.text
        case .accessResponseRead: return TaskPageCopy.logAccessResponseRead.text
        case .taskCreated:
            return event.actorKind == .seat ? TaskPageCopy.logCreatedByAgent.filled(agent) : TaskPageCopy.logCreated.text
        case .taskContractChanged: return TaskPageCopy.logContractChanged.text
        case .taskChanged: return TaskPageCopy.logTaskChanged.text
        case .taskReady: return TaskPageCopy.logReady.text
        case .taskClaimed: return TaskPageCopy.logClaimed.filled(agent)
        case .taskBriefingAcknowledged: return TaskPageCopy.logBriefingRead.filled(agent)
        case .criterionStarted:
            return TaskPageCopy.logCriterionStarted.filled(agent.merging(["criterion": context.criterion(event)]) { $1 })
        case .criterionPassed:
            return TaskPageCopy.logCriterionPassed.filled(agent.merging(["criterion": context.criterion(event)]) { $1 })
        case .criterionReopened:
            return capitalised(TaskPageCopy.logCriterionReopened.filled(["criterion": context.criterion(event)]))
        case .evidenceAttached:
            let copy: TaskPageCopy = event.payload["kind"]?.stringValue == EvidenceKind.note.rawValue
                ? .logEvidenceNote : .logEvidenceLink
            return copy.filled(agent.merging(["criterion": context.criterion(event)]) { $1 })
        case .taskSubmitted: return TaskPageCopy.logSubmitted.filled(agent)
        case .taskReassigned: return TaskPageCopy.logTaskReassigned.text
        case .reviewStarted: return TaskPageCopy.logReviewStarted.filled(agent)
        case .reviewReleased: return reviewReleasedSentence(event, context, agent: agent)
        case .reviewLeaseExpired: return TaskPageCopy.logReviewLeaseExpired.text
        case .reviewPassed: return TaskPageCopy.logReviewPassed.filled(agent)
        case .reviewFailed:
            let failed = context.failedCriteria(event)
            if failed.isEmpty { return TaskPageCopy.logReviewFailed.filled(agent) }
            return TaskPageCopy.logReviewFailedList.filled(agent.merging(["list": failed.joined(separator: ", ")]) { $1 })
        case .taskReturnedForRework: return TaskPageCopy.logReturnedForRework.text
        case .taskDone: return TaskPageCopy.logDone.text
        case .taskCancelled: return TaskPageCopy.logCancelled.text
        case .taskReleased:
            let reason = event.payload["reason"]?.stringValue.flatMap(ReleaseReason.init(rawValue:))
            let copy: TaskPageCopy
            switch reason {
            case .unableToContinue: copy = .logReleasedUnable
            case .notSuitedToThisSeat: copy = .logReleasedNotSuited
            case .stopping: copy = .logReleasedStopping
            case .seatDisabled: copy = .logReleasedSwitchedOff
            case .seatRemoved: copy = .logReleasedRemoved
            case .newPrompt: copy = .logReleasedNewPrompt
            case .deliverTurnedOff:
                return TaskPageCopy.logReleasedDeliverOff.filled(["agent": context.agentGivingBackTask(event)])
            case .blocked: copy = .logReleasedBlocked
            case nil: copy = .logReleasedOther
            }
            return copy.filled(agent)
        case .taskLeaseExpired: return TaskPageCopy.logLeaseExpired.text
        case .holdOpened: return holdOpenedSentence(event, context)
        case .holdClosed: return holdClosedSentence(event, context)
        case .commentAdded:
            return event.actorKind == .owner ? TaskPageCopy.logCommentAdded.text : TaskPageCopy.logCommentAddedByAgent.filled(agent)
        case .questionAsked:
            let copy: TaskPageCopy = event.payload["blocking"]?.boolValue == true ? .logQuestionAskedWaiting : .logQuestionAsked
            return copy.filled(agent)
        case .questionAnswered: return questionAnsweredSentence(event, agent: agent)
        case .questionOverturned: return TaskPageCopy.logQuestionOverturned.text
        case .actionRequested: return TaskPageCopy.logActionRequested.text
        case .actionApproved:
            switch event.actorKind {
            case .owner: return TaskPageCopy.logActionApprovedByOwner.text
            case .seat: return TaskPageCopy.logActionApprovedByAgent.filled(agent)
            case .app: return TaskPageCopy.logActionApproved.text
            }
        case .actionLeaseGranted:
            let builder = context.agent(named: context.uuid(event, "lease_seat_id"))
            return TaskPageCopy.logActionLeaseGranted.filled(["agent": builder])
        // Leverage, as the app, carries out Deploy a live app (FR-177).
        case .actionStopped:
            return (event.actorKind == .app && context.isDeploy(event) ? TaskPageCopy.logDeployStopped : .logActionStopped).text
        case .actionStarted:
            if event.actorKind == .app { return TaskPageCopy.logDeployStarted.text }
            return TaskPageCopy.logActionStarted.filled(agent)
        case .actionReportedDone:
            if event.actorKind == .app { return TaskPageCopy.logDeployDone.text }
            return TaskPageCopy.logActionReportedDone.filled(agent)
        case .actionBuildRequested: return TaskPageCopy.logBuildRequested.text
        case .actionImageRecorded: return TaskPageCopy.logImageRecorded.text
        // Set app share and Remove app (FR-187): the owner's choice; the helper carries it out.
        case .appShareSet:
            return (event.payload["shared"]?.boolValue == true ? TaskPageCopy.logShareOn : .logShareOff).text
        case .appRemoved: return TaskPageCopy.logAppRemoved.text
        // Rename app (FR-205): the owner's, or an admin's from the admin page (HA-28).
        case .appRenamed:
            let admin = event.payload["renamed_by"]?.stringValue == "admin"
            guard let address = event.payload["address"]?.stringValue, !address.isEmpty else {
                return (admin ? TaskPageCopy.logAppRenamedByAdminAlone : .logAppRenamedByOwnerAlone).text
            }
            return (admin ? TaskPageCopy.logAppRenamedByAdmin : .logAppRenamedByOwner).filled(["address": address])
        case .taskSnapshotRecorded: return TaskPageCopy.logSnapshotRecorded.text
        case .actionMarkedDone: return TaskPageCopy.logActionMarkedDone.text
        case .actionWaived: return TaskPageCopy.logActionWaived.text
        case .actionWithdrawn: return TaskPageCopy.logActionWithdrawn.text
        case .actionRevoked: return TaskPageCopy.logActionRevoked.text
        case .actionOverturnRecorded: return TaskPageCopy.logActionOverturnRecorded.text
        case .credentialAdded:
            return TaskPageCopy.logCredentialAdded.filled(["account": capitalised(context.account(context.credentialID(event)))])
        case .credentialRenamed:
            return TaskPageCopy.logCredentialRenamed.filled(["account": context.account(context.credentialID(event))])
        case .credentialCeilingChanged:
            return TaskPageCopy.logCredentialCeilingChanged.filled(["account": context.account(context.credentialID(event))])
        case .credentialRemoved: return TaskPageCopy.logCredentialRemoved.text
        case .credentialOrderChanged:
            return TaskPageCopy.logCredentialOrderChanged.filled(["account": context.account(context.credentialID(event))])
        case .credentialLimitReached: return limitSentence(event, context)
        case .credentialSignedOut:
            let account = capitalised(context.account(context.credentialID(event)))
            guard let seat = context.uuid(event, "seat_id") else {
                return TaskPageCopy.logSignedOutFound.filled(["account": account])
            }
            return TaskPageCopy.logSignedOutStopped.filled(["account": account, "agent": context.agent(named: seat)])
        case .credentialVerified:
            return TaskPageCopy.logVerified.filled(["account": capitalised(context.account(context.credentialID(event)))])
        case .credentialSwitched:
            let seat = context.agent(named: context.uuid(event, "seat_id"))
            let account = context.account(context.credentialID(event))
            guard let from = context.uuid(event, "from_credential_id") else {
                return TaskPageCopy.logSwitched.filled(["agent": seat, "account": account])
            }
            return TaskPageCopy.logSwitchedFrom.filled(["agent": seat, "account": account, "from": context.account(from)])
        case .inboxOpened: return inboxOpenedSentence(event)
        case .inboxResolved: return inboxResolvedSentence(event)
        case .taskPromoted: return TaskPageCopy.logPromoted.text
        case .taskReturned:
            return (context.returnedWhileHeld.contains(event.id) ? TaskPageCopy.logReturned : .logReturnedNoAgent).text
        case .seatConnected: return TaskPageCopy.logSeatConnected.filled(["agent": context.agent(named: event.subjectID)])
        case .seatPaused: return TaskPageCopy.logSeatPaused.filled(["agent": context.agent(named: event.subjectID)])
        case .seatResumed: return TaskPageCopy.logSeatResumed.filled(["agent": context.agent(named: event.subjectID)])
        case .seatChanged: return TaskPageCopy.logSeatChanged.filled(["agent": context.agent(named: event.subjectID)])
        case .seatRemoved: return TaskPageCopy.logSeatRemoved.filled(["agent": context.agent(named: event.subjectID)])
        case .seatRunRestartQueued:
            return TaskPageCopy.logSeatRestartQueued.filled(["agent": context.agent(named: event.subjectID)])
        case .seatRunRestartExhausted:
            return TaskPageCopy.logSeatRestartExhausted.filled(["agent": context.agent(named: event.subjectID)])
        case .seatRunRestartReset:
            return TaskPageCopy.logSeatRestartReset.filled(["agent": context.agent(named: event.subjectID)])
        case .checkQueued: return TaskPageCopy.logCheckQueued.filled(["rule": context.rule(event)])
        case .checkStarted: return TaskPageCopy.logCheckStarted.filled(["rule": context.rule(event)])
        case .checkFinished: return checkFinishedSentence(event, context)
        case .checkOverridden: return overriddenSentence(event, context)
        case .jobQueued, .jobClaimed, .jobFinished, .jobTimedOut, .jobRequeued, .jobWithdrawn:
            return jobSentence(event, context)
        case .ruleCreated: return TaskPageCopy.logRuleCreated.text
        case .ruleChanged: return TaskPageCopy.logRuleChanged.text
        case .ruleEnabled: return TaskPageCopy.logRuleEnabled.text
        case .ruleDisabled: return TaskPageCopy.logRuleDisabled.text
        case .ruleReverted: return TaskPageCopy.logRuleReverted.text
        case .ruleRemoved: return TaskPageCopy.logRuleRemoved.text
        case .costReported: return TaskPageCopy.logCostReported.filled(agent)
        case .projectBuildCommandsChanged: return TaskPageCopy.logProjectBuildCommandsChanged.text
        case .projectBudgetChanged: return TaskPageCopy.logProjectBudgetChanged.text
        case .projectCreated: return TaskPageCopy.logProjectCreated.text
        case .projectPaused: return TaskPageCopy.logProjectPaused.text
        case .projectResumed: return TaskPageCopy.logProjectResumed.text
        case .briefChanged: return TaskPageCopy.logBriefChanged.text
        case .workspaceSettingsChanged: return TaskPageCopy.logWorkspaceSettingsChanged.text
        case .workspaceHostedAccountBound: return TaskPageCopy.logWorkspaceAccountBound.text
        case .contentDeleted:
            return (event.taskID == nil ? TaskPageCopy.logProjectContentDeleted : .logTaskContentDeleted).text
        }
    }

    private static func capitalised(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.uppercased() + text.dropFirst()
    }
}
