import Foundation

public struct QuestionSolution: Codable, Equatable, Sendable {
    public let text: String
    public init(text: String) { self.text = text }
}

public struct AccessSolution: Codable, Equatable, Sendable {
    public let text: String
    public let settles: Bool

    public init(text: String, settles: Bool) {
        self.text = text
        self.settles = settles
    }
}

/// The question, including the assumption the worker can use while it waits.
public struct AskQuestionRequest: Codable, Equatable, Sendable {
    public let text: String
    public let assumption: String
    public let blocking: Bool

    public let solutions: [QuestionSolution]?

    public init(text: String, assumption: String, blocking: Bool, solutions: [QuestionSolution]? = nil) {
        self.text = text
        self.assumption = assumption
        self.blocking = blocking
        self.solutions = solutions
    }
}

public struct RequestAccessRequest: Encodable, Equatable, Sendable {
    public let description: String

    public let solutions: [AccessSolution]?

    public init(description: String, solutions: [AccessSolution]? = nil) {
        self.description = description
        self.solutions = solutions
    }
}

public struct ReportCostRequest: Encodable, Equatable, Sendable {
    public let tokens: Int
    public let spend: Decimal
    /// True when the runner stopped a token's run because its spend reached
    /// the credential's per-run ceiling (FR-077, ADR 0024 item 16). Sent
    /// only when true: absent means false.
    public let runCeilingReached: Bool
    /// Binds unusable recommendation output to the live job that incurred the cost.
    public let jobID: UUID?

    public init(tokens: Int, spend: Decimal, runCeilingReached: Bool = false, jobID: UUID? = nil) {
        self.tokens = tokens
        self.spend = spend
        self.runCeilingReached = runCeilingReached
        self.jobID = jobID
    }

    enum CodingKeys: String, CodingKey {
        case tokens, spend
        case runCeilingReached = "run_ceiling_reached"
        case jobID = "job_id"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tokens, forKey: .tokens)
        try container.encode(spend, forKey: .spend)
        try container.encodeIfPresent(jobID?.contractString, forKey: .jobID)
        if runCeilingReached { try container.encode(true, forKey: .runCeilingReached) }
    }
}

public struct AnswerQuestionRequest: Encodable, Equatable, Sendable {
    public let answer: String

    public init(answer: String) {
        self.answer = answer
    }
}

public struct CreateProjectRequest: Encodable, Equatable, Sendable {
    public let name: String
    public let goal: String?
    public let budget: Decimal?

    public init(name: String, goal: String? = nil, budget: Decimal? = nil) {
        self.name = name
        self.goal = goal
        self.budget = budget
    }
}

public struct BriefEntryInput: Encodable, Equatable, Sendable {
    public let kind: BriefEntryKind
    public let text: String

    public init(kind: BriefEntryKind, text: String) {
        self.kind = kind
        self.text = text
    }
}

public struct EditBriefRequest: Encodable, Equatable, Sendable {
    public let entries: [BriefEntryInput]

    public init(entries: [BriefEntryInput]) {
        self.entries = entries
    }
}

public struct SetProjectBuildCommandsRequest: Encodable, Equatable, Sendable {
    public let buildCommands: [String]

    public init(buildCommands: [String]) {
        self.buildCommands = buildCommands
    }

    enum CodingKeys: String, CodingKey {
        case buildCommands = "build_commands"
    }
}

public struct ChangeBudgetRequest: Encodable, Equatable, Sendable {
    public let budget: Decimal?

    public init(budget: Decimal?) {
        self.budget = budget
    }

    enum CodingKeys: String, CodingKey {
        case budget
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(budget, forKey: .budget)
    }
}

public struct ChangeTaskPriorityRequest: Encodable, Equatable, Sendable {
    public let priority: Priority

    public init(priority: Priority) {
        self.priority = priority
    }
}

public struct ChangeTaskProjectRequest: Encodable, Equatable, Sendable {
    public let projectID: UUID?

    public init(projectID: UUID?) {
        self.projectID = projectID
    }

    enum CodingKeys: String, CodingKey {
        case projectID = "project_id"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeID(projectID, forKey: .projectID)
    }
}

public struct ChangeTaskCapRequest: Encodable, Equatable, Sendable {
    public let budgetCap: Decimal?

    public init(budgetCap: Decimal?) {
        self.budgetCap = budgetCap
    }

    enum CodingKeys: String, CodingKey {
        case budgetCap = "budget_cap"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(budgetCap, forKey: .budgetCap)
    }
}

public struct ReturnForReworkRequest: Encodable, Equatable, Sendable {
    public let criterionIDs: [UUID]
    /// The revision of the Live app card the owner clicked, when the Live
    /// app card sends it (FR-181), or nil.
    public let liveAppRevision: Int?

    public init(criterionIDs: [UUID], liveAppRevision: Int? = nil) {
        self.criterionIDs = criterionIDs
        self.liveAppRevision = liveAppRevision
    }

    enum CodingKeys: String, CodingKey {
        case criterionIDs = "criterion_ids"
        case liveAppRevision = "live_app_revision"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIDs(criterionIDs, forKey: .criterionIDs)
        try container.encodeIfPresent(liveAppRevision, forKey: .liveAppRevision)
    }
}
