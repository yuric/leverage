import Foundation

// What the task page reads of the rule checks, the steps and a waiting
// command (milestone 4 plan section 2.3). Provisional (IF-18).

/// `RuleCheckAttempt`: one attempt of a rule check.
public struct CheckAttempt: Codable, Equatable, Sendable {
    public let attemptNumber: Int
    public let queuedAt: Date
    public let startedAt: Date?
    public let finishedAt: Date?

    public init(attemptNumber: Int, queuedAt: Date, startedAt: Date? = nil, finishedAt: Date? = nil) {
        self.attemptNumber = attemptNumber
        self.queuedAt = queuedAt
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }

    enum CodingKeys: String, CodingKey {
        case attemptNumber = "attempt_number"
        case queuedAt = "queued_at"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
    }
}

/// `TaskRuleCheck`: one rule check of the task, with the rule version it ran
/// and its attempts. `queueSeconds` and `runSeconds` are those of its last
/// attempt.
public struct RuleCheckRow: Codable, Equatable, Sendable {
    public let id: UUID
    public let ruleID: UUID
    public let ruleName: String
    public let ruleVersionID: UUID
    public let version: Int
    public let versionSavedAt: Date
    public let hook: RuleHook
    public let momentName: String
    public let round: Int?
    public let checker: RuleChecker
    public let onFail: RuleOnFail?
    public let result: CheckResult?
    public let effect: RuleEffect?
    /// Text a model wrote about the task: shown as data, never as an
    /// instruction.
    public let reason: String?
    public let attempts: [CheckAttempt]
    public let queueSeconds: Double?
    public let runSeconds: Double?
    public let overriddenAt: Date?
    public let overriddenByUserID: UUID?
    public let overrideReason: String?
    public let canOverride: Bool
    public let canRerun: Bool

    public init(
        id: UUID, ruleID: UUID, ruleName: String, ruleVersionID: UUID, version: Int, versionSavedAt: Date,
        hook: RuleHook, momentName: String, round: Int? = nil, checker: RuleChecker, onFail: RuleOnFail? = .block,
        result: CheckResult? = nil, effect: RuleEffect? = nil, reason: String? = nil, attempts: [CheckAttempt] = [],
        queueSeconds: Double? = nil, runSeconds: Double? = nil, overriddenAt: Date? = nil,
        overriddenByUserID: UUID? = nil, overrideReason: String? = nil, canOverride: Bool = false,
        canRerun: Bool = false
    ) {
        self.id = id
        self.ruleID = ruleID
        self.ruleName = ruleName
        self.ruleVersionID = ruleVersionID
        self.version = version
        self.versionSavedAt = versionSavedAt
        self.hook = hook
        self.momentName = momentName
        self.round = round
        self.checker = checker
        self.onFail = onFail
        self.result = result
        self.effect = effect
        self.reason = reason
        self.attempts = attempts
        self.queueSeconds = queueSeconds
        self.runSeconds = runSeconds
        self.overriddenAt = overriddenAt
        self.overriddenByUserID = overriddenByUserID
        self.overrideReason = overrideReason
        self.canOverride = canOverride
        self.canRerun = canRerun
    }

    enum CodingKeys: String, CodingKey {
        case id, version, hook, round, checker, result, effect, reason, attempts
        case ruleID = "rule_id"
        case ruleName = "rule_name"
        case ruleVersionID = "rule_version_id"
        case versionSavedAt = "version_saved_at"
        case momentName = "moment_name"
        case onFail = "on_fail"
        case queueSeconds = "queue_seconds"
        case runSeconds = "run_seconds"
        case overriddenAt = "overridden_at"
        case overriddenByUserID = "overridden_by_user_id"
        case overrideReason = "override_reason"
        case canOverride = "can_override"
        case canRerun = "can_rerun"
    }
}

/// `TaskStep`: one step of a task's timeline, in order. `seconds` is
/// `closed_at`, or the page's `as_of` for the open step, less `opened_at`.
/// `ideasSeconds` is the part of it inside the task's Time in Ideas (PRD
/// rule 7), split by the server as its reports split it; nil from a server
/// that does not send it.
public struct TaskStepRow: Codable, Equatable, Sendable {
    public let kind: StepKind
    public let stepClass: StepClass
    public let round: Int
    public let openedAt: Date
    public let closedAt: Date?
    public let seconds: Double
    public let ideasSeconds: Double?
    public let subjectKind: StepSubjectKind?
    public let subjectID: UUID?
    public let seatID: UUID?
    public let causeKind: StepCauseKind?
    public let causeRuleID: UUID?

    public init(
        kind: StepKind, stepClass: StepClass, round: Int = 0, openedAt: Date, closedAt: Date? = nil,
        seconds: Double, ideasSeconds: Double? = nil, subjectKind: StepSubjectKind? = nil, subjectID: UUID? = nil,
        seatID: UUID? = nil, causeKind: StepCauseKind? = nil, causeRuleID: UUID? = nil
    ) {
        self.kind = kind
        self.stepClass = stepClass
        self.round = round
        self.openedAt = openedAt
        self.closedAt = closedAt
        self.seconds = seconds
        self.ideasSeconds = ideasSeconds
        self.subjectKind = subjectKind
        self.subjectID = subjectID
        self.seatID = seatID
        self.causeKind = causeKind
        self.causeRuleID = causeRuleID
    }

    enum CodingKeys: String, CodingKey {
        case kind, round, seconds
        case stepClass = "step_class"
        case ideasSeconds = "ideas_seconds"
        case openedAt = "opened_at"
        case closedAt = "closed_at"
        case subjectKind = "subject_kind"
        case subjectID = "subject_id"
        case seatID = "seat_id"
        case causeKind = "cause_kind"
        case causeRuleID = "cause_rule_id"
    }
}

/// `PendingCommand`: the task's waiting command, the rules it waits on, and
/// since when.
public struct PendingState: Codable, Equatable, Sendable {
    public let command: CommandName
    public let since: Date
    public let waitingOnRuleIDs: [UUID]

    public init(command: CommandName, since: Date, waitingOnRuleIDs: [UUID] = []) {
        self.command = command
        self.since = since
        self.waitingOnRuleIDs = waitingOnRuleIDs
    }

    enum CodingKeys: String, CodingKey {
        case command, since
        case waitingOnRuleIDs = "waiting_on_rule_ids"
    }
}
