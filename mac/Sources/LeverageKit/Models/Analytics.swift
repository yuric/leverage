import Foundation

// What the Analytics section of the Rules tab reads (FR-155 to FR-169):
// `get_analytics` answers `Analytics`, the figures, or with `figure` the
// `AnalyticsTaskList` behind one count. Every model mirrors one `Analytics*`
// component of openapi.json, field for field. Spend is reported US dollars;
// seconds and shares are numbers; a statistic with nothing to measure is nil.

/// The project filter of an Analytics read (FR-155): All projects, one
/// project, or No project.
public enum AnalyticsProjectFilter: Hashable, Sendable {
    case all
    case project(UUID)
    case none

    /// The `project_id` query value: nil for All projects.
    public var queryValue: String? {
        switch self {
        case .all: nil
        case .project(let id): id.contractString
        case .none: "none"
        }
    }
}

/// `AnalyticsMeta.project_scope`.
public enum AnalyticsProjectScope: String, Codable, CaseIterable, Sendable {
    case all, one, none
}

/// `AnalyticsMeta.bucket`: days for a period of up to 31 days, otherwise
/// weeks starting on Monday (FR-156).
public enum AnalyticsBucket: String, Codable, CaseIterable, Sendable {
    case day, week
}

/// `AnalyticsCheckResultCount.result`: a check's result, or `overridden` for
/// one held at the re-run limit and let through, or `unfinished`.
public enum AnalyticsCheckResult: String, Codable, CaseIterable, Sendable {
    case passed, failed
    case notApplicable = "not_applicable"
    case applied, error, withdrawn, overridden, unfinished
}

/// `AnalyticsCredentialRef.source`.
public enum AnalyticsCredentialSource: String, Codable, CaseIterable, Sendable {
    case credential
    case removedCredential = "removed_credential"
    case selfConnected = "self_connected"
}

/// `AnalyticsWorkSpend.work`: what a spend report paid for (FR-164):
/// building, reviewing, a job by its kind, or replying in chat. The list
/// grows with the job kinds, so a value this build does not know decodes
/// to `other` with its raw value rather than failing the whole read.
public enum AnalyticsWork: Hashable, Codable, Sendable {
    case building, reviewing, ruleCheck, question, approval, contractDraft, proposeSolutions, replying
    case other(String)

    /// The values this build knows, in the contract's order.
    public static let known: [AnalyticsWork] = [
        .building, .reviewing, .ruleCheck, .question, .approval, .contractDraft, .proposeSolutions, .replying,
    ]

    public init(rawValue: String) {
        self = Self.known.first { $0.rawValue == rawValue } ?? .other(rawValue)
    }

    public var rawValue: String {
        switch self {
        case .building: "building"
        case .reviewing: "reviewing"
        case .ruleCheck: "rule_check"
        case .question: "question"
        case .approval: "approval"
        case .contractDraft: "contract_draft"
        case .proposeSolutions: "propose_solutions"
        case .replying: "replying"
        case .other(let value): value
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// `Analytics`: the figures of one read, from one snapshot (FR-168).
public struct Analytics: Decodable, Equatable, Sendable {
    public let meta: AnalyticsMeta
    public let throughput: AnalyticsThroughput
    public let time: AnalyticsTime
    public let waiting: AnalyticsWaiting
    public let criteria: AnalyticsCriteria
    public let reviews: AnalyticsReviews
    public let ruleChecks: AnalyticsRuleChecks
    public let interruptions: AnalyticsInterruptions
    public let spend: AnalyticsSpend
    public let agents: AnalyticsAgents
    public let outwardActions: AnalyticsOutwardActions
    public let workInProgress: AnalyticsWorkInProgress

    enum CodingKeys: String, CodingKey {
        case meta, throughput, time, waiting, criteria, reviews
        case ruleChecks = "rule_checks"
        case interruptions, spend, agents
        case outwardActions = "outward_actions"
        case workInProgress = "work_in_progress"
    }
}

/// `AnalyticsMeta`.
public struct AnalyticsMeta: Decodable, Equatable, Sendable {
    public let period: AnalyticsPeriod
    public let timeZone: String
    public let projectScope: AnalyticsProjectScope
    public let projectID: UUID?
    public let periodStart: Date?
    public let periodEnd: Date
    public let asOf: Date
    public let asOfSeq: Int
    public let bucket: AnalyticsBucket

    enum CodingKeys: String, CodingKey {
        case period
        case timeZone = "time_zone"
        case projectScope = "project_scope"
        case projectID = "project_id"
        case periodStart = "period_start"
        case periodEnd = "period_end"
        case asOf = "as_of"
        case asOfSeq = "as_of_seq"
        case bucket
    }
}

// MARK: references

/// `AnalyticsTaskRef`: the title is nil when the task's content was deleted.
public struct AnalyticsTaskRef: Decodable, Equatable, Sendable {
    public let taskID: UUID
    public let projectID: UUID?
    public let title: String?
    public let contentDeleted: Bool

    enum CodingKeys: String, CodingKey {
        case taskID = "task_id"
        case projectID = "project_id"
        case title
        case contentDeleted = "content_deleted"
    }
}

/// `AnalyticsProjectRef`: No project when `projectID` is nil.
public struct AnalyticsProjectRef: Decodable, Equatable, Sendable {
    public let projectID: UUID?
    public let name: String?
    public let contentDeleted: Bool

    enum CodingKeys: String, CodingKey {
        case projectID = "project_id"
        case name
        case contentDeleted = "content_deleted"
    }
}

/// `AnalyticsSeatRef`: an agent by the name the owner gave it.
public struct AnalyticsSeatRef: Decodable, Equatable, Sendable {
    public let seatID: UUID
    public let name: String?
    public let removed: Bool

    enum CodingKeys: String, CodingKey {
        case seatID = "seat_id"
        case name, removed
    }
}

/// `AnalyticsRuleRef`.
public struct AnalyticsRuleRef: Decodable, Equatable, Sendable {
    public let ruleID: UUID
    public let name: String?
    public let removed: Bool

    enum CodingKeys: String, CodingKey {
        case ruleID = "rule_id"
        case name, removed
    }
}

/// `AnalyticsCredentialRef`: never an account email.
public struct AnalyticsCredentialRef: Decodable, Equatable, Sendable {
    public let source: AnalyticsCredentialSource
    public let credentialID: UUID?
    public let name: String?

    enum CodingKeys: String, CodingKey {
        case source
        case credentialID = "credential_id"
        case name
    }
}

/// `AnalyticsDurations`: nearest-rank median and 90th percentile; both nil
/// for an empty set.
public struct AnalyticsDurations: Decodable, Equatable, Sendable {
    public let count: Int
    public let medianSeconds: Double?
    public let p90Seconds: Double?

    enum CodingKeys: String, CodingKey {
        case count
        case medianSeconds = "median_seconds"
        case p90Seconds = "p90_seconds"
    }
}

// MARK: throughput (FR-157)

public struct AnalyticsThroughput: Decodable, Equatable, Sendable {
    public let notRecordedBefore: Date?
    public let added: AnalyticsAdded
    public let ready: Int
    public let done: Int
    public let cancelled: Int
    public let returned: Int
    public let returnedForRework: Int
    public let released: Int
    public let leaseExpired: Int
    public let buckets: [AnalyticsThroughputBucket]
    public let timeToDone: AnalyticsDurations
    public let timeInIdeas: AnalyticsDurations

    enum CodingKeys: String, CodingKey {
        case notRecordedBefore = "not_recorded_before"
        case added, ready, done, cancelled, returned
        case returnedForRework = "returned_for_rework"
        case released
        case leaseExpired = "lease_expired"
        case buckets
        case timeToDone = "time_to_done"
        case timeInIdeas = "time_in_ideas"
    }
}

public struct AnalyticsAdded: Decodable, Equatable, Sendable {
    public let total: Int
    public let byOwner: Int
    public let fromGallery: Int
    public let byAgent: Int

    enum CodingKeys: String, CodingKey {
        case total
        case byOwner = "by_owner"
        case fromGallery = "from_gallery"
        case byAgent = "by_agent"
    }
}

/// One day or week, by its first day in the time zone (`YYYY-MM-DD`).
public struct AnalyticsThroughputBucket: Decodable, Equatable, Sendable {
    public let start: String
    public let added: Int
    public let ready: Int
    public let done: Int
    public let cancelled: Int
}

// MARK: where task time goes (FR-158)

public struct AnalyticsTime: Decodable, Equatable, Sendable {
    public let notRecordedBefore: Date?
    public let totalSeconds: Double
    public let byClass: [AnalyticsClassTime]
    public let byKind: [AnalyticsStepKindTime]
    public let ideasSeconds: Double
    public let ideasByKind: [AnalyticsStepKindTime]

    enum CodingKeys: String, CodingKey {
        case notRecordedBefore = "not_recorded_before"
        case totalSeconds = "total_seconds"
        case byClass = "by_class"
        case byKind = "by_kind"
        case ideasSeconds = "ideas_seconds"
        case ideasByKind = "ideas_by_kind"
    }
}

public struct AnalyticsClassTime: Decodable, Equatable, Sendable {
    public let stepClass: StepClass
    public let seconds: Double
    public let share: Double?

    enum CodingKeys: String, CodingKey {
        case stepClass = "step_class"
        case seconds, share
    }
}

public struct AnalyticsStepKindTime: Decodable, Equatable, Sendable {
    public let stepKind: StepKind
    public let stepClass: StepClass
    public let seconds: Double
    public let share: Double?

    enum CodingKeys: String, CodingKey {
        case stepKind = "step_kind"
        case stepClass = "step_class"
        case seconds, share
    }
}

// MARK: waiting (FR-159)

public struct AnalyticsWaiting: Decodable, Equatable, Sendable {
    public let notRecordedBefore: Date?
    public let owner: [AnalyticsHoldWait]
    public let limit: [AnalyticsCredentialWait]
    public let readyCredentialLimitSeconds: Double
    public let readyOtherSeconds: Double
    public let review: [AnalyticsRuleWait]
    public let seatSeconds: Double
    public let builderSeconds: Double
    public let contractSeconds: Double
    public let needsYou: [AnalyticsNeedsYouKind]
    public let questions: AnalyticsQuestions

    enum CodingKeys: String, CodingKey {
        case notRecordedBefore = "not_recorded_before"
        case owner, limit
        case readyCredentialLimitSeconds = "ready_credential_limit_seconds"
        case readyOtherSeconds = "ready_other_seconds"
        case review
        case seatSeconds = "seat_seconds"
        case builderSeconds = "builder_seconds"
        case contractSeconds = "contract_seconds"
        case needsYou = "needs_you"
        case questions
    }
}

/// `wait_owner` time whose hold had this reason.
public struct AnalyticsHoldWait: Decodable, Equatable, Sendable {
    public let reason: HoldReason
    public let seconds: Double
}

public struct AnalyticsCredentialWait: Decodable, Equatable, Sendable {
    public let credential: AnalyticsCredentialRef
    public let seconds: Double
}

/// `wait_review` time caused by a rule, or by none when `rule` is nil.
public struct AnalyticsRuleWait: Decodable, Equatable, Sendable {
    public let rule: AnalyticsRuleRef?
    public let seconds: Double
}

public struct AnalyticsNeedsYouKind: Decodable, Equatable, Sendable {
    public let kind: NeedsYouItem
    public let opened: Int
    public let stillOpen: Int
    public let resolved: AnalyticsDurations

    enum CodingKeys: String, CodingKey {
        case kind, opened
        case stillOpen = "still_open"
        case resolved
    }
}

public struct AnalyticsQuestions: Decodable, Equatable, Sendable {
    public let asked: Int
    public let byBasis: [AnalyticsQuestionBasis]
    public let notAnswered: Int
    public let answered: AnalyticsDurations

    enum CodingKeys: String, CodingKey {
        case asked
        case byBasis = "by_basis"
        case notAnswered = "not_answered"
        case answered
    }
}

public struct AnalyticsQuestionBasis: Decodable, Equatable, Sendable {
    public let basis: QuestionBasis
    public let count: Int
}

// MARK: time per criterion (FR-160)

public struct AnalyticsCriteria: Decodable, Equatable, Sendable {
    public let notRecordedBefore: Date?
    public let onCriterionSeconds: Double
    public let unattributedSeconds: Double
    public let bySeat: [AnalyticsSeatBuildTime]
    public let waitReviewSeconds: Double
    public let reviewSeconds: Double
    public let reworkByRound: [AnalyticsRoundTime]
    public let topCriteria: [AnalyticsTopCriterion]

    enum CodingKeys: String, CodingKey {
        case notRecordedBefore = "not_recorded_before"
        case onCriterionSeconds = "on_criterion_seconds"
        case unattributedSeconds = "unattributed_seconds"
        case bySeat = "by_seat"
        case waitReviewSeconds = "wait_review_seconds"
        case reviewSeconds = "review_seconds"
        case reworkByRound = "rework_by_round"
        case topCriteria = "top_criteria"
    }
}

public struct AnalyticsSeatBuildTime: Decodable, Equatable, Sendable {
    public let seat: AnalyticsSeatRef
    public let onCriterionSeconds: Double
    public let unattributedSeconds: Double

    enum CodingKeys: String, CodingKey {
        case seat
        case onCriterionSeconds = "on_criterion_seconds"
        case unattributedSeconds = "unattributed_seconds"
    }
}

public struct AnalyticsRoundTime: Decodable, Equatable, Sendable {
    public let round: Int
    public let seconds: Double
}

/// A criterion with build time; `text` is nil when its content was deleted.
public struct AnalyticsTopCriterion: Decodable, Equatable, Sendable {
    public let criterionID: UUID
    public let task: AnalyticsTaskRef
    public let text: String?
    public let seconds: Double

    enum CodingKeys: String, CodingKey {
        case criterionID = "criterion_id"
        case task, text, seconds
    }
}

// MARK: reviews (FR-161)

public struct AnalyticsReviews: Decodable, Equatable, Sendable {
    public let notRecordedBefore: Date?
    public let passed: Int
    public let failed: Int
    public let failedUnderCriteria: Int
    public let failedByRule: [AnalyticsRuleCount]
    public let byReviewer: [AnalyticsReviewerCount]
    public let failedByBuilder: [AnalyticsSeatCount]
    public let doneRounds: [AnalyticsRoundCount]
    public let doneAtFirstReview: AnalyticsFirstReview
    public let reassigned: Int
    public let roundsExceeded: Int
    public let reviewReleased: Int
    public let reviewLeaseExpired: Int

    enum CodingKeys: String, CodingKey {
        case notRecordedBefore = "not_recorded_before"
        case passed, failed
        case failedUnderCriteria = "failed_under_criteria"
        case failedByRule = "failed_by_rule"
        case byReviewer = "by_reviewer"
        case failedByBuilder = "failed_by_builder"
        case doneRounds = "done_rounds"
        case doneAtFirstReview = "done_at_first_review"
        case reassigned
        case roundsExceeded = "rounds_exceeded"
        case reviewReleased = "review_released"
        case reviewLeaseExpired = "review_lease_expired"
    }
}

public struct AnalyticsRuleCount: Decodable, Equatable, Sendable {
    public let rule: AnalyticsRuleRef
    public let count: Int
}

public struct AnalyticsReviewerCount: Decodable, Equatable, Sendable {
    public let seat: AnalyticsSeatRef
    public let passed: Int
    public let failed: Int
}

public struct AnalyticsSeatCount: Decodable, Equatable, Sendable {
    public let seat: AnalyticsSeatRef
    public let count: Int
}

public struct AnalyticsRoundCount: Decodable, Equatable, Sendable {
    public let round: Int
    public let tasks: Int
}

public struct AnalyticsFirstReview: Decodable, Equatable, Sendable {
    public let tasks: Int
    public let of: Int
    public let share: Double?
}

// MARK: rule checks (FR-162)

public struct AnalyticsRuleChecks: Decodable, Equatable, Sendable {
    public let notRecordedBefore: Date?
    public let rules: [AnalyticsRuleChecksRow]

    enum CodingKeys: String, CodingKey {
        case notRecordedBefore = "not_recorded_before"
        case rules
    }
}

public struct AnalyticsRuleChecksRow: Decodable, Equatable, Sendable {
    public let rule: AnalyticsRuleRef
    public let attempts: Int
    public let averageQueueSeconds: Double?
    public let averageRunSeconds: Double?
    public let heldUpSeconds: Double
    public let blockedSeconds: Double
    public let waitOwnerSeconds: Double
    public let waitReviewSeconds: Double
    public let tokens: Int
    public let spend: Decimal
    public let results: [AnalyticsCheckResultCount]
    public let overrides: Int

    enum CodingKeys: String, CodingKey {
        case rule, attempts
        case averageQueueSeconds = "average_queue_seconds"
        case averageRunSeconds = "average_run_seconds"
        case heldUpSeconds = "held_up_seconds"
        case blockedSeconds = "blocked_seconds"
        case waitOwnerSeconds = "wait_owner_seconds"
        case waitReviewSeconds = "wait_review_seconds"
        case tokens, spend, results, overrides
    }
}

public struct AnalyticsCheckResultCount: Decodable, Equatable, Sendable {
    public let result: AnalyticsCheckResult
    public let count: Int
}

// MARK: interruptions (FR-163)

public struct AnalyticsInterruptions: Decodable, Equatable, Sendable {
    public let notRecordedBefore: Date?
    public let total: Int
    public let byCredential: [AnalyticsCredentialInterruptions]
    public let byWindow: [AnalyticsWindowCount]
    public let jobs: [AnalyticsJobInterruption]
    public let recovery: AnalyticsRecovery
    public let waitLimitSeconds: Double
    public let waitReadyCredentialLimitSeconds: Double
    public let handoffs: [AnalyticsHandoff]
    public let restarts: AnalyticsRestarts

    enum CodingKeys: String, CodingKey {
        case notRecordedBefore = "not_recorded_before"
        case total
        case byCredential = "by_credential"
        case byWindow = "by_window"
        case jobs, recovery
        case waitLimitSeconds = "wait_limit_seconds"
        case waitReadyCredentialLimitSeconds = "wait_ready_credential_limit_seconds"
        case handoffs, restarts
    }
}

public struct AnalyticsCredentialInterruptions: Decodable, Equatable, Sendable {
    public let credential: AnalyticsCredentialRef
    public let limits: Int
    public let signOuts: Int

    enum CodingKeys: String, CodingKey {
        case credential, limits
        case signOuts = "sign_outs"
    }
}

public struct AnalyticsWindowCount: Decodable, Equatable, Sendable {
    public let window: LimitWindow
    public let count: Int
}

public struct AnalyticsJobInterruption: Decodable, Equatable, Sendable {
    public let credential: AnalyticsCredentialRef
    public let jobKind: JobKind
    public let count: Int

    enum CodingKeys: String, CodingKey {
        case credential
        case jobKind = "job_kind"
        case count
    }
}

/// Recovery times of the interruptions that name no job. `ceilingSeconds`
/// and `aboveCeiling` are nil when the workspace has no ceiling.
public struct AnalyticsRecovery: Decodable, Equatable, Sendable {
    public let byHandoff: Int
    public let byAgent: Int
    public let byTaskEnding: Int
    public let stillOpen: Int
    public let durations: AnalyticsDurations
    public let longestSeconds: Double?
    public let ceilingSeconds: Int?
    public let aboveCeiling: Int?

    enum CodingKeys: String, CodingKey {
        case byHandoff = "by_handoff"
        case byAgent = "by_agent"
        case byTaskEnding = "by_task_ending"
        case stillOpen = "still_open"
        case durations
        case longestSeconds = "longest_seconds"
        case ceilingSeconds = "ceiling_seconds"
        case aboveCeiling = "above_ceiling"
    }
}

public struct AnalyticsHandoff: Decodable, Equatable, Sendable {
    public let from: AnalyticsCredentialRef
    public let to: AnalyticsCredentialRef
    public let count: Int
}

public struct AnalyticsRestarts: Decodable, Equatable, Sendable {
    public let queued: Int
    public let exhausted: Int
    public let reset: Int
}

// MARK: spend (FR-164)

public struct AnalyticsSpend: Decodable, Equatable, Sendable {
    public let notRecordedBefore: Date?
    public let tokens: Int
    public let spend: Decimal
    public let buckets: [AnalyticsSpendBucket]
    public let byProject: [AnalyticsProjectSpend]
    public let topTasks: [AnalyticsTopTask]
    public let byWork: [AnalyticsWorkSpend]
    public let byCredential: [AnalyticsCredentialSpend]
    public let budgets: [AnalyticsBudget]
    public let overCap: Int

    enum CodingKeys: String, CodingKey {
        case notRecordedBefore = "not_recorded_before"
        case tokens, spend, buckets
        case byProject = "by_project"
        case topTasks = "top_tasks"
        case byWork = "by_work"
        case byCredential = "by_credential"
        case budgets
        case overCap = "over_cap"
    }
}

public struct AnalyticsSpendBucket: Decodable, Equatable, Sendable {
    public let start: String
    public let tokens: Int
    public let spend: Decimal
}

public struct AnalyticsProjectSpend: Decodable, Equatable, Sendable {
    public let project: AnalyticsProjectRef
    public let tokens: Int
    public let spend: Decimal
}

public struct AnalyticsTopTask: Decodable, Equatable, Sendable {
    public let task: AnalyticsTaskRef
    public let tokens: Int
    public let spend: Decimal
}

public struct AnalyticsWorkSpend: Decodable, Equatable, Sendable {
    public let work: AnalyticsWork
    public let tokens: Int
    public let spend: Decimal
}

public struct AnalyticsCredentialSpend: Decodable, Equatable, Sendable {
    public let credential: AnalyticsCredentialRef
    public let tokens: Int
    public let spend: Decimal
}

/// A project's budget against its spend, for all time; `budget` is nil when
/// it has none.
public struct AnalyticsBudget: Decodable, Equatable, Sendable {
    public let project: AnalyticsProjectRef
    public let budget: Decimal?
    public let spent: Decimal
}

// MARK: by agent (FR-165)

public struct AnalyticsAgents: Decodable, Equatable, Sendable {
    public let seats: [AnalyticsAgent]
}

public struct AnalyticsAgent: Decodable, Equatable, Sendable {
    public let seat: AnalyticsSeatRef
    public let workingSeconds: Double
    public let builtDone: Int
    public let reviewsEnded: Int
    public let firstReviewShare: Double?
    public let onCriterionShare: Double?
    public let tokens: Int
    public let spend: Decimal
    public let interruptions: Int
    public let restarts: Int

    enum CodingKeys: String, CodingKey {
        case seat
        case workingSeconds = "working_seconds"
        case builtDone = "built_done"
        case reviewsEnded = "reviews_ended"
        case firstReviewShare = "first_review_share"
        case onCriterionShare = "on_criterion_share"
        case tokens, spend, interruptions, restarts
    }
}

// MARK: outward actions (FR-166)

public struct AnalyticsOutwardActions: Decodable, Equatable, Sendable {
    public let notRecordedBefore: Date?
    public let requested: Int
    public let approvedByOwner: Int
    public let approvedByOrchestrator: Int
    public let reportedDone: Int
    public let markedDone: Int
    public let waived: Int
    public let stopped: Int
    public let withdrawn: Int
    public let revoked: Int
    public let toApproval: AnalyticsDurations
    public let approvalsOverturned: Int
    public let answersOverturned: Int

    enum CodingKeys: String, CodingKey {
        case notRecordedBefore = "not_recorded_before"
        case requested
        case approvedByOwner = "approved_by_owner"
        case approvedByOrchestrator = "approved_by_orchestrator"
        case reportedDone = "reported_done"
        case markedDone = "marked_done"
        case waived, stopped, withdrawn, revoked
        case toApproval = "to_approval"
        case approvalsOverturned = "approvals_overturned"
        case answersOverturned = "answers_overturned"
    }
}

// MARK: work in progress (FR-167)

public struct AnalyticsWorkInProgress: Decodable, Equatable, Sendable {
    public let tasks: Int
    public let byKind: [AnalyticsWorkInProgressKind]
    public let openSteps: [AnalyticsOpenStep]

    enum CodingKeys: String, CodingKey {
        case tasks
        case byKind = "by_kind"
        case openSteps = "open_steps"
    }
}

public struct AnalyticsWorkInProgressKind: Decodable, Equatable, Sendable {
    public let stepKind: StepKind
    public let tasks: Int

    enum CodingKeys: String, CodingKey {
        case stepKind = "step_kind"
        case tasks
    }
}

public struct AnalyticsOpenStep: Decodable, Equatable, Sendable {
    public let task: AnalyticsTaskRef
    public let stepKind: StepKind
    public let openedAt: Date
    public let seconds: Double

    enum CodingKeys: String, CodingKey {
        case task
        case stepKind = "step_kind"
        case openedAt = "opened_at"
        case seconds
    }
}

// MARK: the tasks behind a figure (FR-169)

/// `AnalyticsTaskList`: every task behind one figure, in the figure's order.
public struct AnalyticsTaskList: Decodable, Equatable, Sendable {
    public let meta: AnalyticsMeta
    public let figure: AnalyticsFigure
    public let value: String?
    public let total: Int
    public let tasks: [AnalyticsTaskRow]
}

/// One task behind a figure, with its state now and the measure the figure
/// sorts by; a measure the figure does not have is nil.
public struct AnalyticsTaskRow: Decodable, Equatable, Sendable {
    public let task: AnalyticsTaskRef
    public let state: TaskState
    public let seconds: Double?
    public let count: Int?
    public let tokens: Int?
    public let spend: Decimal?
}
