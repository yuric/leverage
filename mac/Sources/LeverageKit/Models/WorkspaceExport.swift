import Foundation

// `WorkspaceExport` and the components it names (FR-085): a portable,
// readable copy of the workspace's projects and tasks. Timestamps stay the
// contract's own strings and enumerated values stay plain strings, so a file
// written today still reads after the lists grow. A nullable field is always
// written, as `null`, because every field of the contract is required.

/// `WorkspaceExport`.
public struct WorkspaceExport: Codable, Equatable, Sendable {
    public static let currentFormatVersion = 3

    public let format: String
    public let formatVersion: Int
    public let exportedAt: String
    public let asOfSeq: Int
    public let projects: [ExportProject]
    public let tasks: [ExportTask]
    /// Version 1 predates these three collections.
    public let labels: [WorkspaceLabel]?
    public let views: [ExportSavedView]?
    public let chat: [ExportChatMessage]?
    /// Projects left out because their content was deleted.
    public let deletedProjects: Int
    /// Tasks left out because their content was deleted.
    public let deletedTasks: Int

    public init(
        format: String = "leverage-workspace-export", formatVersion: Int = WorkspaceExport.currentFormatVersion, exportedAt: String, asOfSeq: Int,
        projects: [ExportProject], tasks: [ExportTask], deletedProjects: Int, deletedTasks: Int,
        labels: [WorkspaceLabel] = [], views: [ExportSavedView] = [], chat: [ExportChatMessage] = []
    ) {
        self.format = format
        self.formatVersion = formatVersion
        self.exportedAt = exportedAt
        self.asOfSeq = asOfSeq
        self.projects = projects
        self.tasks = tasks
        self.deletedProjects = deletedProjects
        self.deletedTasks = deletedTasks
        self.labels = labels
        self.views = views
        self.chat = chat
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(String.self, forKey: .format)
        formatVersion = try c.decode(Int.self, forKey: .formatVersion)
        guard (1...Self.currentFormatVersion).contains(formatVersion) else {
            throw DecodingError.dataCorruptedError(
                forKey: .formatVersion, in: c, debugDescription: "Unsupported workspace export version.")
        }

        exportedAt = try c.decode(String.self, forKey: .exportedAt)
        asOfSeq = try c.decode(Int.self, forKey: .asOfSeq)
        projects = try c.decode([ExportProject].self, forKey: .projects)
        tasks = try c.decode([ExportTask].self, forKey: .tasks)
        deletedProjects = try c.decode(Int.self, forKey: .deletedProjects)
        deletedTasks = try c.decode(Int.self, forKey: .deletedTasks)
        if formatVersion == 1 {
            labels = try c.decodeIfPresent([WorkspaceLabel].self, forKey: .labels)
            views = try c.decodeIfPresent([ExportSavedView].self, forKey: .views)
            chat = try c.decodeIfPresent([ExportChatMessage].self, forKey: .chat)
        } else {
            labels = try c.decode([WorkspaceLabel].self, forKey: .labels)
            views = try c.decode([ExportSavedView].self, forKey: .views)
            chat = try c.decode([ExportChatMessage].self, forKey: .chat)
        }
        // Version 3 requires each action's app address and grant (FR-085).
        if formatVersion >= 3, tasks.contains(where: { $0.actions.contains { !$0.carriesHostedFields } }) {
            throw DecodingError.dataCorruptedError(
                forKey: .tasks, in: c, debugDescription: "A version 3 action lacks app_address or grant_id.")
        }
    }

    /// The keys of the current contract.
    public static let contractKeys = [
        "format", "format_version", "exported_at", "as_of_seq", "projects", "tasks", "deleted_projects",
        "deleted_tasks", "labels", "views", "chat",
    ]

    enum CodingKeys: String, CodingKey {
        case format
        case formatVersion = "format_version"
        case exportedAt = "exported_at"
        case asOfSeq = "as_of_seq"
        case projects, tasks, labels, views, chat
        case deletedProjects = "deleted_projects"
        case deletedTasks = "deleted_tasks"
    }
}

/// `ExportProject`.
public struct ExportProject: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let goal: String
    public let imaginarium: Bool
    public let createdAt: String
    public let brief: [ExportBriefEntry]
    public let buildCommands: [String]?

    public init(
        id: String, name: String, goal: String, imaginarium: Bool, createdAt: String, brief: [ExportBriefEntry],
        buildCommands: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.goal = goal
        self.imaginarium = imaginarium
        self.createdAt = createdAt
        self.brief = brief
        self.buildCommands = buildCommands
    }

    enum CodingKeys: String, CodingKey {
        case id, name, goal, imaginarium
        case createdAt = "created_at"
        case brief
        case buildCommands = "build_commands"
    }
}

/// `ExportBriefEntry`: kind is `rule`, `decision` or `lesson`.
public struct ExportBriefEntry: Codable, Equatable, Sendable {
    public let kind: String
    public let text: String

    public init(kind: String, text: String) {
        self.kind = kind
        self.text = text
    }
}

/// `ExportTask`.
public struct ExportTask: Codable, Equatable, Sendable {
    public let id: String
    public let projectID: String?
    public let title: String
    public let details: String
    public let workReference: String?
    public let state: String
    public let priority: String
    public let round: Int
    public let imaginariumEntryID: String?
    public let createdAt: String
    public let updatedAt: String
    public let criteria: [ExportCriterion]
    public let actions: [ExportAction]
    public let questions: [ExportQuestion]
    public let comments: [ExportComment]
    public let reviews: [ExportReview]
    public let timeline: [ExportEvent]
    public let commitSummaries: [String]?
    public let delegateSeatID: String?
    public let delegateName: String?
    public let tags: [ExportTaskTag]?
    public let labelIDs: [String]?

    public init(
        id: String, projectID: String?, title: String, details: String, workReference: String?, state: String,
        priority: String, round: Int, imaginariumEntryID: String?, createdAt: String, updatedAt: String,
        criteria: [ExportCriterion], actions: [ExportAction], questions: [ExportQuestion],
        comments: [ExportComment], reviews: [ExportReview], timeline: [ExportEvent],
        delegateSeatID: String? = nil, delegateName: String? = nil, tags: [ExportTaskTag] = [], labelIDs: [String] = [],
        commitSummaries: [String]? = nil
    ) {
        self.id = id
        self.projectID = projectID
        self.title = title
        self.details = details
        self.workReference = workReference
        self.state = state
        self.priority = priority
        self.round = round
        self.imaginariumEntryID = imaginariumEntryID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.criteria = criteria
        self.actions = actions
        self.questions = questions
        self.comments = comments
        self.reviews = reviews
        self.timeline = timeline
        self.commitSummaries = commitSummaries
        self.delegateSeatID = delegateSeatID
        self.delegateName = delegateName
        self.tags = tags
        self.labelIDs = labelIDs
    }

    enum CodingKeys: String, CodingKey {
        case id
        case projectID = "project_id"
        case title, details
        case workReference = "work_reference"
        case state, priority, round
        case imaginariumEntryID = "imaginarium_entry_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case criteria, actions, questions, comments, reviews, timeline, tags
        case commitSummaries = "commit_summaries"
        case delegateSeatID = "delegate_seat_id", delegateName = "delegate_name", labelIDs = "label_ids"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(projectID, forKey: .projectID)
        try c.encode(title, forKey: .title)
        try c.encode(details, forKey: .details)
        try c.encode(workReference, forKey: .workReference)
        try c.encode(state, forKey: .state)
        try c.encode(priority, forKey: .priority)
        try c.encode(round, forKey: .round)
        try c.encode(imaginariumEntryID, forKey: .imaginariumEntryID)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(criteria, forKey: .criteria)
        try c.encode(actions, forKey: .actions)
        try c.encode(questions, forKey: .questions)
        try c.encode(comments, forKey: .comments)
        try c.encode(reviews, forKey: .reviews)
        try c.encode(timeline, forKey: .timeline)
        try c.encodeIfPresent(commitSummaries, forKey: .commitSummaries)
        if tags != nil || labelIDs != nil || delegateSeatID != nil || delegateName != nil {
            try c.encode(delegateSeatID, forKey: .delegateSeatID)
            try c.encode(delegateName ?? delegateSeatID, forKey: .delegateName)
            try c.encodeIfPresent(tags, forKey: .tags)
            try c.encodeIfPresent(labelIDs, forKey: .labelIDs)
        }
    }
}

/// `ExportCriterion`: kind is `build` or `review`, state `open`, `started` or `passed`.
public struct ExportCriterion: Codable, Equatable, Sendable {
    public let position: Int
    public let kind: String
    public let text: String
    public let state: String
    public let passedAt: String?
    public let evidence: [ExportEvidence]

    public init(
        position: Int, kind: String, text: String, state: String, passedAt: String?, evidence: [ExportEvidence]
    ) {
        self.position = position
        self.kind = kind
        self.text = text
        self.state = state
        self.passedAt = passedAt
        self.evidence = evidence
    }

    enum CodingKeys: String, CodingKey {
        case position, kind, text, state
        case passedAt = "passed_at"
        case evidence
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(position, forKey: .position)
        try c.encode(kind, forKey: .kind)
        try c.encode(text, forKey: .text)
        try c.encode(state, forKey: .state)
        try c.encode(passedAt, forKey: .passedAt)
        try c.encode(evidence, forKey: .evidence)
    }
}

/// `ExportEvidence`: kind is `link` or `note`.
public struct ExportEvidence: Codable, Equatable, Sendable {
    public let kind: String
    public let value: String
    public let createdAt: String

    public init(kind: String, value: String, createdAt: String) {
        self.kind = kind
        self.value = value
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case kind, value
        case createdAt = "created_at"
    }
}

/// `ExportAction`: an outward action of the contract. Version 3 adds a
/// deploy's live app address, `null` once the app is removed, and the
/// identifier of its latest push grant (FR-085), both `null` on any other
/// action. An action read from a
/// version 1 or 2 file has neither key and is written back without them.
public struct ExportAction: Codable, Equatable, Sendable {
    public let position: Int
    public let kind: String
    public let description: String
    public let state: String
    public let appAddress: String?
    public let grantID: String?
    /// Whether the action carries the version 3 keys `app_address` and `grant_id`.
    public let carriesHostedFields: Bool

    public init(
        position: Int, kind: String, description: String, state: String, appAddress: String? = nil,
        grantID: String? = nil
    ) {
        self.position = position
        self.kind = kind
        self.description = description
        self.state = state
        self.appAddress = appAddress
        self.grantID = grantID
        carriesHostedFields = true
    }

    enum CodingKeys: String, CodingKey {
        case position, kind, description, state
        case appAddress = "app_address"
        case grantID = "grant_id"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        position = try c.decode(Int.self, forKey: .position)
        kind = try c.decode(String.self, forKey: .kind)
        description = try c.decode(String.self, forKey: .description)
        state = try c.decode(String.self, forKey: .state)
        carriesHostedFields = c.contains(.appAddress) && c.contains(.grantID)
        appAddress = try c.decodeIfPresent(String.self, forKey: .appAddress)
        grantID = try c.decodeIfPresent(String.self, forKey: .grantID)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(position, forKey: .position)
        try c.encode(kind, forKey: .kind)
        try c.encode(description, forKey: .description)
        try c.encode(state, forKey: .state)
        if carriesHostedFields {
            try c.encode(appAddress, forKey: .appAddress)
            try c.encode(grantID, forKey: .grantID)
        }
    }
}

/// `ExportQuestion`.
public struct ExportQuestion: Codable, Equatable, Sendable {
    public let text: String
    public let assumption: String?
    public let blocking: Bool
    public let outcome: String
    public let answer: String?
    public let basis: String?
    public let askedBy: String
    public let askedAt: String
    public let answeredAt: String?

    public init(
        text: String, assumption: String?, blocking: Bool, outcome: String, answer: String?, basis: String?,
        askedBy: String, askedAt: String, answeredAt: String?
    ) {
        self.text = text
        self.assumption = assumption
        self.blocking = blocking
        self.outcome = outcome
        self.answer = answer
        self.basis = basis
        self.askedBy = askedBy
        self.askedAt = askedAt
        self.answeredAt = answeredAt
    }

    enum CodingKeys: String, CodingKey {
        case text, assumption, blocking, outcome, answer, basis
        case askedBy = "asked_by"
        case askedAt = "asked_at"
        case answeredAt = "answered_at"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        try c.encode(assumption, forKey: .assumption)
        try c.encode(blocking, forKey: .blocking)
        try c.encode(outcome, forKey: .outcome)
        try c.encode(answer, forKey: .answer)
        try c.encode(basis, forKey: .basis)
        try c.encode(askedBy, forKey: .askedBy)
        try c.encode(askedAt, forKey: .askedAt)
        try c.encode(answeredAt, forKey: .answeredAt)
    }
}

/// `ExportComment`: author kind is `owner` or `seat`.
public struct ExportComment: Codable, Equatable, Sendable {
    public let authorKind: String
    public let author: String
    public let text: String
    public let createdAt: String

    public init(authorKind: String, author: String, text: String, createdAt: String) {
        self.authorKind = authorKind
        self.author = author
        self.text = text
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case authorKind = "author_kind"
        case author, text
        case createdAt = "created_at"
    }
}

/// `ExportReview`: one review round.
public struct ExportReview: Codable, Equatable, Sendable {
    public let round: Int
    public let handoffNote: String?
    public let reviewer: String?
    public let verdict: String?
    public let notes: String?
    public let createdAt: String

    public init(
        round: Int, handoffNote: String?, reviewer: String?, verdict: String?, notes: String?, createdAt: String
    ) {
        self.round = round
        self.handoffNote = handoffNote
        self.reviewer = reviewer
        self.verdict = verdict
        self.notes = notes
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case round
        case handoffNote = "handoff_note"
        case reviewer, verdict, notes
        case createdAt = "created_at"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(round, forKey: .round)
        try c.encode(handoffNote, forKey: .handoffNote)
        try c.encode(reviewer, forKey: .reviewer)
        try c.encode(verdict, forKey: .verdict)
        try c.encode(notes, forKey: .notes)
        try c.encode(createdAt, forKey: .createdAt)
    }
}

/// `ExportEvent`: one event of the task's log, without its payload.
public struct ExportEvent: Codable, Equatable, Sendable {
    public let seq: Int
    public let at: String
    public let type: String
    public let actorKind: String
    public let actor: String

    public init(seq: Int, at: String, type: String, actorKind: String, actor: String) {
        self.seq = seq
        self.at = at
        self.type = type
        self.actorKind = actorKind
        self.actor = actor
    }

    enum CodingKeys: String, CodingKey {
        case seq, at, type
        case actorKind = "actor_kind"
        case actor
    }
}
