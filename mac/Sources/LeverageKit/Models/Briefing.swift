import Foundation

/// `BriefingVersions`: what a briefing was built from.
public struct BriefingVersions: Codable, Equatable, Sendable {
    public let ruleVersionIDs: [UUID]
    public let briefVersion: Int
    public let roleFileVersion: String?
    public let contractVersion: Int

    public init(ruleVersionIDs: [UUID] = [], briefVersion: Int = 0, roleFileVersion: String?, contractVersion: Int) {
        self.ruleVersionIDs = ruleVersionIDs
        self.briefVersion = briefVersion
        self.roleFileVersion = roleFileVersion
        self.contractVersion = contractVersion
    }

    enum CodingKeys: String, CodingKey {
        case ruleVersionIDs = "rule_version_ids"
        case briefVersion = "brief_version"
        case roleFileVersion = "role_file_version"
        case contractVersion = "contract_version"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ruleVersionIDs = try container.decode([UUID].self, forKey: .ruleVersionIDs)
        briefVersion = try container.decode(Int.self, forKey: .briefVersion)
        roleFileVersion = try container.decode(String?.self, forKey: .roleFileVersion)
        contractVersion = try container.decode(Int.self, forKey: .contractVersion)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ruleVersionIDs, forKey: .ruleVersionIDs)
        try container.encode(briefVersion, forKey: .briefVersion)
        try container.encode(roleFileVersion, forKey: .roleFileVersion)
        try container.encode(contractVersion, forKey: .contractVersion)
    }
}

/// `BriefingRule`: a rule the briefing carries.
public struct BriefingRule: Codable, Equatable, Sendable {
    public let ruleID: UUID
    public let ruleVersionID: UUID
    public let key: String
    public let name: String
    public let instruction: String?
    public let mayApply: Bool

    public init(ruleID: UUID, ruleVersionID: UUID, key: String, name: String, instruction: String?, mayApply: Bool) {
        self.ruleID = ruleID
        self.ruleVersionID = ruleVersionID
        self.key = key
        self.name = name
        self.instruction = instruction
        self.mayApply = mayApply
    }

    enum CodingKeys: String, CodingKey {
        case key, name, instruction
        case ruleID = "rule_id"
        case ruleVersionID = "rule_version_id"
        case mayApply = "may_apply"
    }
}

/// `BriefEntry`: one entry of a project's brief.
public struct BriefEntry: Codable, Equatable, Sendable {
    public let id: UUID
    public let projectID: UUID
    public let kind: BriefEntryKind
    public let text: String
    public let authorKind: ActorKind
    public let authorID: UUID?

    public init(id: UUID, projectID: UUID, kind: BriefEntryKind, text: String, authorKind: ActorKind, authorID: UUID?) {
        self.id = id
        self.projectID = projectID
        self.kind = kind
        self.text = text
        self.authorKind = authorKind
        self.authorID = authorID
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, text
        case projectID = "project_id"
        case authorKind = "author_kind"
        case authorID = "author_id"
    }
}

/// `BriefingContract`: the task's contract as the briefing gives it.
public struct BriefingContract: Codable, Equatable, Sendable {
    public let contractVersion: Int
    public let title: String
    public let details: String?
    public let criteria: [Criterion]
    public let actions: [Action]

    public init(contractVersion: Int, title: String, details: String?, criteria: [Criterion], actions: [Action] = []) {
        self.contractVersion = contractVersion
        self.title = title
        self.details = details
        self.criteria = criteria
        self.actions = actions
    }

    enum CodingKeys: String, CodingKey {
        case title, details, criteria, actions
        case contractVersion = "contract_version"
    }
}

/// `Briefing`: what a seat reads and acknowledges before it works.
public struct Briefing: Codable, Equatable, Sendable {
    /// The authenticated digest recorded for this review's frozen files (FR-173).
    public let reviewSnapshotHash: String?
    public let hash: String
    public let versions: BriefingVersions
    public let rules: [BriefingRule]
    public let brief: [BriefEntry]
    public let roleFile: String?
    public let workRules: [String]?
    public let buildCommands: [String]
    public let buildCommandsEnabled: Bool
    public let contract: BriefingContract
    /// The task's answers. They do not change the briefing hash.
    public let answers: [AnsweredQuestion]
    /// Questions asked by the reference runner during the current builder lease.
    public let builderQuestions: [String: UUID]
    public let builderTagAccess: [String]
    public var tags: [BriefingTag]
    /// The task's comments, oldest first. They do not change the briefing hash.
    public let comments: [TaskComment]
    /// A builder's briefing: the task's earlier runs, oldest first, each
    /// with the path of its transcript (FR-201). The transcripts are not in
    /// the briefing, and the list does not change the briefing hash. Empty
    /// when the server sends none.
    public let previousRuns: [TaskRun]

    public init(
        hash: String, versions: BriefingVersions, rules: [BriefingRule] = [], brief: [BriefEntry] = [],
        roleFile: String?, contract: BriefingContract, answers: [AnsweredQuestion] = [], workRules: [String]? = nil,
        builderQuestions: [String: UUID] = [:], builderTagAccess: [String] = [],
        comments: [TaskComment] = [], tags: [BriefingTag] = [], reviewSnapshotHash: String? = nil,
        previousRuns: [TaskRun] = [], buildCommands: [String] = [], buildCommandsEnabled: Bool = false
    ) {
        self.reviewSnapshotHash = reviewSnapshotHash
        self.hash = hash
        self.versions = versions
        self.rules = rules
        self.brief = brief
        self.roleFile = roleFile
        self.workRules = workRules
        self.contract = contract
        self.answers = answers
        self.tags = tags
        self.builderQuestions = builderQuestions
        self.builderTagAccess = builderTagAccess
        self.comments = comments
        self.previousRuns = previousRuns
        self.buildCommands = buildCommands
        self.buildCommandsEnabled = buildCommandsEnabled
    }

    enum CodingKeys: String, CodingKey {
        case hash, versions, rules, brief, contract, answers, comments, tags
        case previousRuns = "previous_runs"
        case buildCommands = "build_commands"
        case buildCommandsEnabled = "build_commands_enabled"
        case roleFile = "role_file"
        case workRules = "work_rules"
        case reviewSnapshotHash = "review_snapshot_hash"
        case builderTagAccess = "builder_tag_access"
        case builderQuestions = "builder_questions"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hash = try container.decode(String.self, forKey: .hash)
        reviewSnapshotHash = try container.decodeIfPresent(String.self, forKey: .reviewSnapshotHash)
        versions = try container.decode(BriefingVersions.self, forKey: .versions)
        rules = try container.decode([BriefingRule].self, forKey: .rules)
        brief = try container.decode([BriefEntry].self, forKey: .brief)
        roleFile = try container.decode(String?.self, forKey: .roleFile)
        workRules = try container.decodeIfPresent([String].self, forKey: .workRules)
        contract = try container.decode(BriefingContract.self, forKey: .contract)
        answers = try container.decode([AnsweredQuestion].self, forKey: .answers)
        builderTagAccess = try container.decodeIfPresent([String].self, forKey: .builderTagAccess) ?? []
        builderQuestions = try container.decodeIfPresent([String: UUID].self, forKey: .builderQuestions) ?? [:]
        tags = try container.decodeIfPresent([BriefingTag].self, forKey: .tags) ?? []
        comments = try container.decodeIfPresent([TaskComment].self, forKey: .comments) ?? []
        buildCommands = try container.decodeIfPresent([String].self, forKey: .buildCommands) ?? []
        buildCommandsEnabled = try container.decodeIfPresent(Bool.self, forKey: .buildCommandsEnabled) ?? false
        previousRuns = try container.decodeIfPresent([TaskRun].self, forKey: .previousRuns) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(hash, forKey: .hash)
        try container.encodeIfPresent(reviewSnapshotHash, forKey: .reviewSnapshotHash)
        try container.encode(versions, forKey: .versions)
        try container.encode(rules, forKey: .rules)
        try container.encode(brief, forKey: .brief)
        try container.encode(roleFile, forKey: .roleFile)
        try container.encodeIfPresent(workRules, forKey: .workRules)
        try container.encode(contract, forKey: .contract)
        try container.encode(answers, forKey: .answers)
        if !builderTagAccess.isEmpty { try container.encode(builderTagAccess, forKey: .builderTagAccess) }
        if !builderQuestions.isEmpty {
            try container.encode(builderQuestions.mapValues(\.contractString), forKey: .builderQuestions)
        }
        try container.encode(tags, forKey: .tags)
        try container.encode(comments, forKey: .comments)
        try container.encode(buildCommands, forKey: .buildCommands)
        try container.encode(buildCommandsEnabled, forKey: .buildCommandsEnabled)
        if !previousRuns.isEmpty { try container.encode(previousRuns, forKey: .previousRuns) }
    }
}

/// `BriefingResponse`: `GET /v1/tasks/{id}/briefing` and the review's.
public struct BriefingResponse: Codable, Equatable, Sendable {
    public let briefing: Briefing
    public let workReference: String?
    /// The notes of the failed reviews of earlier rounds, for the builder.
    public let reviewNotes: [ReviewNote]

    public init(briefing: Briefing, workReference: String?, reviewNotes: [ReviewNote] = []) {
        self.briefing = briefing
        self.workReference = workReference
        self.reviewNotes = reviewNotes
    }

    enum CodingKeys: String, CodingKey {
        case briefing
        case workReference = "work_reference"
        case reviewNotes = "review_notes"
    }
}
