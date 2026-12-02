import Foundation

/// The owner's live view of the agents, ordered by the server.
public struct AgentFloor: Decodable, Equatable, Sendable {
    public let cards: [FloorCard]
    public let disabledSeats: [NamedSeat]
    public let counts: [FloorCount]
    public let reportedSpend: Decimal
    public let done: Int
    public let asOf: Date

    enum CodingKeys: String, CodingKey {
        case cards, counts, done
        case disabledSeats = "disabled_seats"
        case reportedSpend = "reported_spend"
        case asOf = "as_of"
    }
}

public struct NamedSeat: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

public struct FloorCount: Decodable, Equatable, Sendable {
    public let state: FloorState
    public let count: Int
}

public struct FloorCard: Decodable, Equatable, Identifiable, Sendable {
    public let seat: Seat
    public let state: FloorState
    public let since: Date?
    public let work: FloorWork?
    public let nextBuildTask: FloorTask?
    public let openMentionAttemptID: UUID?
    public let replyStartedAt: Date?
    public let waitingForCredentialID: UUID?
    public let credentialName: String?
    public let resetAt: Date?
    public let waitReason: String?
    public let oldestItem: InboxItem?
    public let moreItems: Int

    public var id: UUID { seat.id }

    enum CodingKeys: String, CodingKey {
        case seat, state, since, work
        case nextBuildTask = "next_build_task"
        case openMentionAttemptID = "open_mention_attempt_id"
        case replyStartedAt = "reply_started_at"
        case waitingForCredentialID = "waiting_for_credential_id"
        case credentialName = "credential_name"
        case resetAt = "reset_at"
        case waitReason = "wait_reason"
        case oldestItem = "oldest_item"
        case moreItems = "more_items"
    }
}

public struct FloorTask: Codable, Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let projectID: UUID?
    public let projectName: String?

    public init(id: UUID, title: String, projectID: UUID? = nil, projectName: String? = nil) {
        self.id = id
        self.title = title
        self.projectID = projectID
        self.projectName = projectName
    }

    enum CodingKeys: String, CodingKey {
        case id, title
        case projectID = "project_id"
        case projectName = "project_name"
    }
}

public enum FloorWork: Decodable, Equatable, Sendable {
    case task(FloorTask, startedAt: Date, criterion: String?, passed: Int, total: Int, spent: Decimal)
    case provisional(FloorTask, startedAt: Date)
    case review(FloorTask, startedAt: Date)
    case job(JobKind, task: FloorTask?, startedAt: Date)

    enum CodingKeys: String, CodingKey {
        case kind, task, criterion, passed, total, spent
        case startedAt = "started_at"
        case jobKind = "job_kind"
    }

    private enum Kind: String, Decodable { case task, provisional, review, job }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try fields.decode(Kind.self, forKey: .kind)
        let start = try fields.decode(Date.self, forKey: .startedAt)
        switch kind {
        case .task:
            self = try .task(
                fields.decode(FloorTask.self, forKey: .task), startedAt: start,
                criterion: fields.decodeIfPresent(String.self, forKey: .criterion),
                passed: fields.decode(Int.self, forKey: .passed),
                total: fields.decode(Int.self, forKey: .total),
                spent: fields.decode(Decimal.self, forKey: .spent))
        case .provisional:
            self = try .provisional(fields.decode(FloorTask.self, forKey: .task), startedAt: start)
        case .review:
            self = try .review(fields.decode(FloorTask.self, forKey: .task), startedAt: start)
        case .job:
            self = try .job(
                fields.decode(JobKind.self, forKey: .jobKind),
                task: fields.decodeIfPresent(FloorTask.self, forKey: .task), startedAt: start)
        }
    }
}
