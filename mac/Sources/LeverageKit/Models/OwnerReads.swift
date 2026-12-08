import Foundation

// The owner's reads. Each provisional read carries `as_of_seq`, the log
// position of what it returns (MA-20).

/// `SetupState`: whether an owner exists yet (IN-2).
public struct SetupState: Codable, Equatable, Sendable {
    public let ownerExists: Bool

    public init(ownerExists: Bool) {
        self.ownerExists = ownerExists
    }

    enum CodingKeys: String, CodingKey {
        case ownerExists = "owner_exists"
    }
}

/// The signed-in owner's identity (FR-001). Printed with the email removed.
public struct OwnerSessionIdentity: Codable, Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable {
    public let emailAddress: String
    public let asOfSeq: Int

    public init(emailAddress: String, asOfSeq: Int) {
        self.emailAddress = emailAddress
        self.asOfSeq = asOfSeq
    }

    enum CodingKeys: String, CodingKey {
        case emailAddress = "email_address"
        case asOfSeq = "as_of_seq"
    }

    public var description: String { "OwnerSessionIdentity(emailAddress: [removed], asOfSeq: \(asOfSeq))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["asOfSeq": asOfSeq]) }
}

/// `BoardTask`: one card of the board.
public struct BoardTask: Codable, Equatable, Sendable {
    public var labels: [WorkspaceLabel] { storedLabels ?? [] }
    public var agentID: UUID? { storedAgentID ?? task.holderSeatID ?? task.builderSeatID ?? task.delegateSeatID }
    private let storedLabels: [WorkspaceLabel]?
    private let storedAgentID: UUID?
    public var tags: [OwnerTaskTag]?
    public let delegation: TaskDelegation?
    public let task: TaskSummary
    public let blocked: Bool
    public let holdReasons: [HoldReason]
    public let waitingForCredentialID: UUID?
    public let waitingUntil: Date?
    /// The task's open Needs you item, if any (MA-29).
    public let inboxItem: InboxItem?
    /// A transition of the task is pending and no hold is open (RD-27).
    public let checking: Bool
    /// The reason of the failed check behind an open `contract_incomplete`
    /// hold, or nil (RD-27). Text a model wrote: shown as data.
    public let checkReason: String?
    public let waitsForBuilder: Bool
    public let waitsForStrongerAgent: Bool
    /// Whether an independent seat can review this waiting task, when supplied by the board.
    public let reviewerSeatExists: Bool?
    public let lastChangedAt: Date?

    public init(
        task: TaskSummary, blocked: Bool = false, holdReasons: [HoldReason] = [],
        waitingForCredentialID: UUID? = nil, waitingUntil: Date? = nil, inboxItem: InboxItem? = nil,
        checking: Bool = false, checkReason: String? = nil,
        waitsForBuilder: Bool = false, waitsForStrongerAgent: Bool = false, reviewerSeatExists: Bool? = nil,
        delegation: TaskDelegation? = nil, labels: [WorkspaceLabel] = [], agentID: UUID? = nil, lastChangedAt: Date? = nil
    ) {
        self.task = task
        self.storedLabels = labels
        self.storedAgentID = agentID
        self.lastChangedAt = lastChangedAt
        self.blocked = blocked
        self.holdReasons = holdReasons
        self.waitingForCredentialID = waitingForCredentialID
        self.waitingUntil = waitingUntil
        self.inboxItem = inboxItem
        self.checking = checking
        self.checkReason = checkReason
        self.delegation = delegation
        self.waitsForBuilder = waitsForBuilder
        self.waitsForStrongerAgent = waitsForStrongerAgent
        self.reviewerSeatExists = reviewerSeatExists
    }

    enum CodingKeys: String, CodingKey {
        case tags, delegation
        case storedLabels = "labels"
        case storedAgentID = "agent_id"
        case lastChangedAt = "last_changed_at"
        case task, blocked, checking
        case holdReasons = "hold_reasons"
        case waitingForCredentialID = "waiting_for_credential_id"
        case waitingUntil = "waiting_until"
        case inboxItem = "inbox_item"
        case checkReason = "check_reason"
        case waitsForBuilder = "waits_for_builder"
        case waitsForStrongerAgent = "waits_for_stronger_agent"
        case reviewerSeatExists = "reviewer_seat_exists"
    }
}

/// `Board`: `GET /v1/owner/board`.
public struct Board: Codable, Equatable, Sendable {
    public let tasks: [BoardTask]
    public let asOfSeq: Int
    /// Whether any reviewer seat exists (SC-11).
    public let reviewerSeatExists: Bool

    public let asOf: Date?

    public init(tasks: [BoardTask], asOfSeq: Int, reviewerSeatExists: Bool, asOf: Date? = nil) {
        self.tasks = tasks
        self.asOf = asOf
        self.asOfSeq = asOfSeq
        self.reviewerSeatExists = reviewerSeatExists
    }

    enum CodingKeys: String, CodingKey {
        case tasks
        case asOf = "as_of"
        case asOfSeq = "as_of_seq"
        case reviewerSeatExists = "reviewer_seat_exists"
    }
}

/// `LogName`: a name a task's log shows for a seat or a credential.
public struct LogName: Codable, Equatable, Sendable {
    public let kind: LogNameKind
    public let id: UUID
    public let name: String

    public init(kind: LogNameKind, id: UUID, name: String) {
        self.kind = kind
        self.id = id
        self.name = name
    }
}

/// `Event`: one event of the log.
public struct EventRecord: Codable, Equatable, Sendable {
    public let id: UUID
    public let workspaceID: UUID
    public let seq: Int
    public let at: Date
    public let effectiveAt: Date
    public let type: EventType
    public let schemaVersion: Int
    public let actorKind: ActorKind
    public let actorID: UUID?
    public let projectID: UUID?
    public let taskID: UUID?
    public let round: Int?
    public let subjectKind: EventSubjectKind?
    public let subjectID: UUID?
    public let causeID: UUID?
    public let commandID: String?
    public let payload: [String: JSONValue]

    public init(
        id: UUID, workspaceID: UUID, seq: Int, at: Date, effectiveAt: Date? = nil, type: EventType,
        schemaVersion: Int = 1, actorKind: ActorKind, actorID: UUID? = nil, projectID: UUID? = nil,
        taskID: UUID? = nil, round: Int? = nil, subjectKind: EventSubjectKind? = nil, subjectID: UUID? = nil,
        causeID: UUID? = nil, commandID: String? = nil, payload: [String: JSONValue] = [:]
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.seq = seq
        self.at = at
        self.effectiveAt = effectiveAt ?? at
        self.type = type
        self.schemaVersion = schemaVersion
        self.actorKind = actorKind
        self.actorID = actorID
        self.projectID = projectID
        self.taskID = taskID
        self.round = round
        self.subjectKind = subjectKind
        self.subjectID = subjectID
        self.causeID = causeID
        self.commandID = commandID
        self.payload = payload
    }

    enum CodingKeys: String, CodingKey {
        case id, seq, at, type, round, payload
        case workspaceID = "workspace_id"
        case effectiveAt = "effective_at"
        case schemaVersion = "schema_version"
        case actorKind = "actor_kind"
        case actorID = "actor_id"
        case projectID = "project_id"
        case taskID = "task_id"
        case subjectKind = "subject_kind"
        case subjectID = "subject_id"
        case causeID = "cause_id"
        case commandID = "command_id"
    }
}

/// `EventsPage`: `GET /v1/owner/events`.
public struct EventsPage: Codable, Equatable, Sendable {
    public let events: [EventRecord]
    /// The owner's notes named by events on this page, including erased notes.
    public let notes: [InboxNote]?
    /// The `after_seq` to ask with next.
    public let nextAfterSeq: Int

    public init(events: [EventRecord], nextAfterSeq: Int, notes: [InboxNote]? = nil) {
        self.events = events
        self.notes = notes
        self.nextAfterSeq = nextAfterSeq
    }

    enum CodingKeys: String, CodingKey {
        case events, notes
        case nextAfterSeq = "next_after_seq"
    }
}

/// `TaskPage`: `GET /v1/owner/tasks/{id}`, with the task's events and the
/// names its log needs (IN-35).
public struct TaskPage: Codable, Equatable, Sendable {
    public var labels: [WorkspaceLabel] { storedLabels ?? [] }
    private let storedLabels: [WorkspaceLabel]?
    public var tags: [OwnerTaskTag]?
    public let delegation: TaskDelegation?
    public var blockedReleaseSeatIDs: [UUID]?
    /// Whether the server offers new Wait tags (FR-222). An older server omits it.
    public var waitTagsOffered: Bool {
        get { storedWaitTagsOffered ?? false }
        set { storedWaitTagsOffered = newValue }
    }
    private var storedWaitTagsOffered: Bool?
    public var inverseTags: [OwnerTaskTag]?
    public let task: TaskSummary
    public let criteria: [Criterion]
    public let actions: [Action]
    public let questions: [Question]
    public var comments: [TaskComment] { storedComments ?? [] }
    // An older server omits this field.
    private let storedComments: [TaskComment]?
    public var mentions: [OwnerMentionStatus] { storedMentions ?? [] }
    private let storedMentions: [OwnerMentionStatus]?
    public let holds: [Hold]
    public let reviews: [Review]
    public let inboxItems: [InboxItem]
    public let events: [EventRecord]
    public let names: [LogName]
    public let reviewerSeatExists: Bool
    public let asOfSeq: Int
    /// The task's recovery times, oldest start first (HE-17, HE-18).
    public let recoveryTimes: [RecoveryTime]
    /// The account the task waits for, as its board card names it, from
    /// the same reading (HM-40, HE-15, HE-16).
    public let waitingForCredentialID: UUID?
    /// When that account resets, as its board card says.
    public let waitingUntil: Date?
    /// The task's steps in order, from `task_steps` (RD-24).
    public let steps: [TaskStepRow]
    /// The task's lifetime to `asOf`: the sum of its steps' seconds.
    public let lifetimeSeconds: Double
    /// The database time the open step and the lifetime are measured to.
    public let asOf: Date
    /// The task's rule checks in order of creation (RD-28).
    public let ruleChecks: [RuleCheckRow]
    /// The waiting command and what it waits on, or nil.
    public let pending: PendingState?
    /// Where a contract draft stands (RD-37).
    public let draft: DraftState
    public let anyActionStarted: Bool
    /// The Live app card's facts, or nil for a task with no Deploy a live
    /// app or from a server that predates them (FR-181).
    public let liveApp: LiveApp?
    /// The task's runs, oldest first (FR-204). An older server omits them.
    public var runs: [TaskRun] { storedRuns ?? [] }
    private let storedRuns: [TaskRun]?
    /// True only while the server's agent actions switch is on: Edit
    /// contract then offers an action's condition (FR-210).
    public var agentActionsEnabled: Bool? = nil

    public init(
        task: TaskSummary, criteria: [Criterion] = [], actions: [Action] = [], questions: [Question] = [],
        holds: [Hold] = [], waitingForCredentialID: UUID? = nil, waitingUntil: Date? = nil, reviews: [Review] = [],
        inboxItems: [InboxItem] = [], events: [EventRecord] = [], names: [LogName] = [],
        recoveryTimes: [RecoveryTime] = [], reviewerSeatExists: Bool, asOfSeq: Int,
        steps: [TaskStepRow] = [], lifetimeSeconds: Double = 0, asOf: Date = Date(timeIntervalSince1970: 0),
        ruleChecks: [RuleCheckRow] = [], pending: PendingState? = nil, draft: DraftState = .none,
        anyActionStarted: Bool = false, comments: [TaskComment] = [], liveApp: LiveApp? = nil,
        mentions: [OwnerMentionStatus] = [], delegation: TaskDelegation? = nil, labels: [WorkspaceLabel] = [],
        runs: [TaskRun] = [], waitTagsOffered: Bool = false
    ) {
        self.storedWaitTagsOffered = waitTagsOffered
        self.task = task
        self.storedRuns = runs
        self.storedLabels = labels
        self.criteria = criteria
        self.actions = actions
        self.questions = questions
        self.storedComments = comments
        self.storedMentions = mentions
        self.delegation = delegation
        self.holds = holds
        self.waitingForCredentialID = waitingForCredentialID
        self.waitingUntil = waitingUntil
        self.reviews = reviews
        self.inboxItems = inboxItems
        self.events = events
        self.names = names
        self.recoveryTimes = recoveryTimes
        self.reviewerSeatExists = reviewerSeatExists
        self.asOfSeq = asOfSeq
        self.steps = steps
        self.lifetimeSeconds = lifetimeSeconds
        self.asOf = asOf
        self.ruleChecks = ruleChecks
        self.pending = pending
        self.draft = draft
        self.anyActionStarted = anyActionStarted
        self.liveApp = liveApp
    }

    enum CodingKeys: String, CodingKey {
        case tags, delegation
        case storedLabels = "labels"
        case blockedReleaseSeatIDs = "blocked_release_seat_ids"
        case storedWaitTagsOffered = "wait_tags_offered"
        case inverseTags = "inverse_tags"
        case task, criteria, actions, questions, holds, reviews, events, names, steps, pending, draft
        case liveApp = "live_app"
        case storedRuns = "runs"
        case storedComments = "comments"
        case storedMentions = "mentions"
        case lifetimeSeconds = "lifetime_seconds"
        case asOf = "as_of"
        case ruleChecks = "rule_checks"
        case inboxItems = "inbox_items"
        case waitingForCredentialID = "waiting_for_credential_id"
        case waitingUntil = "waiting_until"
        case recoveryTimes = "recovery_times"
        case anyActionStarted = "any_action_started"
        case reviewerSeatExists = "reviewer_seat_exists"
        case asOfSeq = "as_of_seq"
        case agentActionsEnabled = "agent_actions_enabled"
    }
}

/// What a seat may do. All three are on by default for a new seat.
public struct SeatPermissions: Codable, Equatable, Sendable {
    public var work: Bool
    public var deliver: Bool
    public var create: Bool

    public init(work: Bool = true, deliver: Bool = true, create: Bool = true) {
        self.work = work
        self.deliver = deliver
        self.create = create
    }
}

/// `ManageAgents` (FR-207): the limits a seat with Manage agents works
/// within. A seat with no limits of the owner's has the server's default
/// ones, which the reads carry as these four.
public struct ManageAgents: Codable, Equatable, Sendable {
    /// The roles the seat may give: Builder or General, as the server enforces.
    public var roles: [SeatRole]
    public var credentialIDs: [UUID]
    /// The providers an agent that connects on its own may name.
    public var providers: [Provider]
    public var mostAtOnce: Int

    public init(roles: [SeatRole], credentialIDs: [UUID], providers: [Provider], mostAtOnce: Int) {
        self.roles = roles
        self.credentialIDs = credentialIDs
        self.providers = providers
        self.mostAtOnce = mostAtOnce
    }

    enum CodingKeys: String, CodingKey {
        case roles, providers
        case credentialIDs = "credential_ids"
        case mostAtOnce = "most_at_once"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(roles, forKey: .roles)
        try container.encodeIDs(credentialIDs, forKey: .credentialIDs)
        try container.encode(providers, forKey: .providers)
        try container.encode(mostAtOnce, forKey: .mostAtOnce)
    }
}

/// `BoardReadPermission`: whether a seat may read the board, and of which
/// projects (FR-213). Present only while the server offers it.
public struct BoardReadPermission: Codable, Equatable, Sendable {
    public var on: Bool
    public var projectIDs: [UUID]

    public init(on: Bool = false, projectIDs: [UUID] = []) {
        self.on = on
        self.projectIDs = projectIDs
    }

    enum CodingKeys: String, CodingKey {
        case on
        case projectIDs = "project_ids"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(on, forKey: .on)
        try container.encodeIDs(projectIDs, forKey: .projectIDs)
    }
}

/// `Seat`: one agent seat.
public struct Seat: Codable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let provider: Provider
    public let model: String?
    public let effort: String?
    public let role: SeatRole
    public let strengthRank: Int?
    /// The login it runs on; nil for a seat that connects on its own.
    public let credentialID: UUID?
    public let enabled: Bool
    public let permissions: SeatPermissions
    public let paused: Bool
    public let lastPolledAt: Date?
    public let runState: SeatRunState?
    public let removedAt: Date?
    public let wantedRunning: Bool
    /// The login the seat's current run is on: the one its seat token was
    /// issued for. Nil when the seat has no run (HD-3).
    public let runCredentialID: UUID?
    /// Why the seat's last run ended; nil when no run has ended (HD-3).
    public let runStopReason: RunStopReason?
    /// Whether the server has heard from a seat that connects on its own recently.
    public let present: Bool?
    /// True for an automatic restart, false when its failure item is open.
    public let restartPending: Bool?
    /// Add outward actions (FR-211); present only while the server's switch is on.
    public let mayAddActions: Bool?
    /// The seat's board read; nil when the server does not offer it.
    public let boardRead: BoardReadPermission?
    /// The seat's limits now, the default ones included; nil while Manage
    /// agents is off for it. Absent while the server's kill switch is off (FR-207).
    public let manageAgents: ManageAgents?
    /// The seat that added this one (FR-208); nil when the owner did, or when
    /// the server's switch is off and the field is absent.
    public let addedBySeatID: UUID?
    /// The adding seat's name, kept after that seat is removed.
    public let addedByName: String?

    public init(
        id: UUID, name: String, provider: Provider, model: String? = nil, effort: String? = nil, role: SeatRole,
        strengthRank: Int? = nil, credentialID: UUID? = nil, enabled: Bool = true, paused: Bool = false,
        lastPolledAt: Date? = nil, runState: SeatRunState? = nil, removedAt: Date? = nil, wantedRunning: Bool = false,
        runCredentialID: UUID? = nil, runStopReason: RunStopReason? = nil, permissions: SeatPermissions = .init(),
        present: Bool? = nil, restartPending: Bool? = nil, mayAddActions: Bool? = nil, boardRead: BoardReadPermission? = nil,
        manageAgents: ManageAgents? = nil, addedBySeatID: UUID? = nil, addedByName: String? = nil
    ) {
        self.mayAddActions = mayAddActions
        self.boardRead = boardRead
        self.manageAgents = manageAgents
        self.addedBySeatID = addedBySeatID
        self.addedByName = addedByName
        self.id = id
        self.name = name
        self.provider = provider
        self.model = model
        self.effort = effort
        self.role = role
        self.strengthRank = strengthRank
        self.credentialID = credentialID
        self.enabled = enabled
        self.permissions = permissions
        self.paused = paused
        self.lastPolledAt = lastPolledAt
        self.runState = runState
        self.removedAt = removedAt
        self.wantedRunning = wantedRunning
        self.runCredentialID = runCredentialID
        self.runStopReason = runStopReason
        self.present = present
        self.restartPending = restartPending
    }

    enum CodingKeys: String, CodingKey {
        case id, name, provider, model, effort, role, enabled, paused, permissions, present
        case strengthRank = "strength_rank"
        case credentialID = "credential_id"
        case lastPolledAt = "last_polled_at"
        case runState = "run_state"
        case removedAt = "removed_at"
        case wantedRunning = "wanted_running"
        case runCredentialID = "run_credential_id"
        case runStopReason = "run_stop_reason"
        case restartPending = "restart_pending"
        case mayAddActions = "may_add_actions"
        case boardRead = "board_read"
        case manageAgents = "manage_agents"
        case addedBySeatID = "added_by_seat_id"
        case addedByName = "added_by_name"
    }
}

/// `SeatsList`: `GET /v1/owner/seats`.
public struct SeatsList: Codable, Equatable, Sendable {
    public let seats: [Seat]
    public let asOfSeq: Int
    /// True only while the server's agent actions switch is on (FR-210).
    public let agentActionsEnabled: Bool?
    /// True only while the server offers the board read; absent means off.
    public let boardReadOffered: Bool

    public init(seats: [Seat], asOfSeq: Int, agentActionsEnabled: Bool? = nil, boardReadOffered: Bool = false) {
        self.seats = seats
        self.asOfSeq = asOfSeq
        self.agentActionsEnabled = agentActionsEnabled
        self.boardReadOffered = boardReadOffered
    }

    enum CodingKeys: String, CodingKey {
        case seats
        case asOfSeq = "as_of_seq"
        case agentActionsEnabled = "agent_actions_enabled"
        case boardReadOffered = "board_read_offered"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seats = try container.decode([Seat].self, forKey: .seats)
        asOfSeq = try container.decode(Int.self, forKey: .asOfSeq)
        agentActionsEnabled = try container.decodeIfPresent(Bool.self, forKey: .agentActionsEnabled)
        boardReadOffered = try container.decodeIfPresent(Bool.self, forKey: .boardReadOffered) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(seats, forKey: .seats)
        try container.encode(asOfSeq, forKey: .asOfSeq)
        try container.encodeIfPresent(agentActionsEnabled, forKey: .agentActionsEnabled)
        if boardReadOffered { try container.encode(true, forKey: .boardReadOffered) }
    }
}

/// `SystemHealth`: `GET /v1/owner/health` (IN-33).
public struct SystemHealth: Codable, Equatable, Sendable {
    public let sweepLastRanAt: Date?
    /// More than 120 seconds since the sweep last ran.
    public let sweepLate: Bool
    public let helperLastReportedAt: Date?
    public let queuedHelperRequests: Int
    public let readyTasks: Int
    public let waitingReviews: Int
    public let orchestrator: OrchestratorState
    /// When the newest backup was made; nil when none was (HB-4).
    public let backupLastRanAt: Date?
    /// True when the newest backup is more than 26 hours old, or when there
    /// is none and the workspace is more than an hour old (HB-4).
    public let backupLate: Bool
    /// Rule checks queued and not claimed, plus those held with
    /// `check_error`, counted at each read (RD-18).
    public let waitingChecks: Int

    public init(
        sweepLastRanAt: Date?, sweepLate: Bool, helperLastReportedAt: Date?, queuedHelperRequests: Int,
        readyTasks: Int, waitingReviews: Int, orchestrator: OrchestratorState = .notSetUp,
        backupLastRanAt: Date? = nil, backupLate: Bool = false, waitingChecks: Int = 0
    ) {
        self.sweepLastRanAt = sweepLastRanAt
        self.sweepLate = sweepLate
        self.helperLastReportedAt = helperLastReportedAt
        self.queuedHelperRequests = queuedHelperRequests
        self.readyTasks = readyTasks
        self.waitingReviews = waitingReviews
        self.orchestrator = orchestrator
        self.backupLastRanAt = backupLastRanAt
        self.backupLate = backupLate
        self.waitingChecks = waitingChecks
    }

    enum CodingKeys: String, CodingKey {
        case orchestrator
        case sweepLastRanAt = "sweep_last_ran_at"
        case sweepLate = "sweep_late"
        case helperLastReportedAt = "helper_last_reported_at"
        case queuedHelperRequests = "queued_helper_requests"
        case readyTasks = "ready_tasks"
        case waitingReviews = "waiting_reviews"
        case backupLastRanAt = "backup_last_ran_at"
        case backupLate = "backup_late"
        case waitingChecks = "waiting_checks"
    }
}

public enum LandingPromptConnection: String, Codable, CaseIterable, Sendable {
    case http
    case mcp
}

/// `JoinInstructions`: what an authenticated seat reads when it joins.
public struct JoinInstructions: Codable, Equatable, Sendable {
    public let text: String
    public let role: SeatRole
    public let connection: LandingPromptConnection

    public let permissions: SeatPermissions
    /// The provider's models for a Prompt seat. Nil for a seat the app runs.
    public let models: [Model]?
    /// True only while the API's agent actions switch is on (FR-210); the
    /// server leaves it out otherwise.
    public let agentActionsEnabled: Bool?
    /// The gated agent operations (`GatedAgentTools`) whose server setting
    /// is on, for the MCP server to add to its tools. Nil, and absent from
    /// the encoded value, while every such setting is off (FR-215).
    public let gatedOperations: [String]?
    /// Present only while the agent management switch is on and the seat has
    /// Manage agents (FR-207).
    public let manageAgents: ManageAgents?
    /// Present only while the switch is on and a seat added this one.
    public let addedBySeatID: UUID?

    public struct Model: Codable, Equatable, Sendable {
        public let id: String
        public let efforts: [String]

        public init(id: String, efforts: [String]) {
            self.id = id
            self.efforts = efforts
        }
    }

    public init(
        text: String, role: SeatRole, connection: LandingPromptConnection,
        permissions: SeatPermissions = .init(), models: [Model]? = nil, agentActionsEnabled: Bool? = nil,
        gatedOperations: [String]? = nil, manageAgents: ManageAgents? = nil, addedBySeatID: UUID? = nil
    ) {
        self.manageAgents = manageAgents
        self.addedBySeatID = addedBySeatID
        self.text = text
        self.role = role
        self.connection = connection
        self.permissions = permissions
        self.models = models
        self.agentActionsEnabled = agentActionsEnabled
        self.gatedOperations = gatedOperations
    }

    enum CodingKeys: String, CodingKey {
        case text, role, connection, permissions, models
        case agentActionsEnabled = "agent_actions_enabled"
        case gatedOperations = "gated_operations"
        case manageAgents = "manage_agents"
        case addedBySeatID = "added_by_seat_id"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encode(role, forKey: .role)
        try container.encode(connection, forKey: .connection)
        try container.encode(permissions, forKey: .permissions)
        try container.encode(models, forKey: .models)
        try container.encodeIfPresent(agentActionsEnabled, forKey: .agentActionsEnabled)
        try container.encodeIfPresent(gatedOperations, forKey: .gatedOperations)
        try container.encodeIfPresent(manageAgents, forKey: .manageAgents)
        try container.encodeIfPresent(addedBySeatID, forKey: .addedBySeatID)
    }
}

/// `TaskCreatedResult`: what Add task returns.
public struct TaskCreatedResult: Codable, Equatable, Sendable {
    public let taskID: UUID

    public init(taskID: UUID) {
        self.taskID = taskID
    }

    enum CodingKeys: String, CodingKey {
        case taskID = "task_id"
    }
}
