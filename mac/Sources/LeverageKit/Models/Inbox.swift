import Foundation

/// `InboxPage`: `GET /v1/owner/inbox`. The open Needs you items; with
/// `after_seq`, only those whose `inbox.opened` has a higher `seq` (HM-29).
public struct InboxPage: Codable, Equatable, Sendable {
    public let items: [InboxItem]
    /// The `after_seq` to ask with next.
    public let nextAfterSeq: Int

    public init(items: [InboxItem], nextAfterSeq: Int) {
        self.items = items
        self.nextAfterSeq = nextAfterSeq
    }

    enum CodingKeys: String, CodingKey {
        case items
        case nextAfterSeq = "next_after_seq"
    }
}

/// The option the server displayed. Several numbered entries may run one choice.
public struct InboxSolution: Codable, Equatable, Sendable {
    public let choice: InboxChoice
    public let text: String
    public let shownValues: [String: JSONValue]
    public let recommended: Bool
    public let reason: String?

    public init(choice: InboxChoice, text: String, shownValues: [String: JSONValue] = [:],
                recommended: Bool = false, reason: String? = nil) {
        self.choice = choice
        self.text = text
        self.shownValues = shownValues
        self.recommended = recommended
        self.reason = reason
    }

    enum CodingKeys: String, CodingKey {
        case choice, text, recommended, reason
        case shownValues = "shown_values"
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(choice, forKey: .choice)
        try values.encode(text, forKey: .text)
        try values.encode(shownValues, forKey: .shownValues)
        try values.encode(recommended, forKey: .recommended)
        try values.encode(reason, forKey: .reason)
    }
}

public struct SolutionBinding: Codable, Hashable, Sendable {
    public let itemID: UUID
    public let revision: Int
    public let choice: InboxChoice
    public var shownValues: [String: JSONValue]

    public init(itemID: UUID, revision: Int, choice: InboxChoice, shownValues: [String: JSONValue]) {
        self.itemID = itemID
        self.revision = revision
        self.choice = choice
        self.shownValues = shownValues
    }

    enum CodingKeys: String, CodingKey {
        case revision, choice
        case itemID = "item_id"
        case shownValues = "shown_values"
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeID(itemID, forKey: .itemID)
        try values.encode(revision, forKey: .revision)
        try values.encode(choice, forKey: .choice)
        try values.encode(shownValues, forKey: .shownValues)
    }
}

public struct InboxNote: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let inboxItemID: UUID
    public let text: String?
    public let createdAt: Date

    public init(id: UUID, inboxItemID: UUID, text: String?, createdAt: Date) {
        self.id = id
        self.inboxItemID = inboxItemID
        self.text = text
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, text
        case inboxItemID = "inbox_item_id"
        case createdAt = "created_at"
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeID(id, forKey: .id)
        try values.encodeID(inboxItemID, forKey: .inboxItemID)
        try values.encode(text, forKey: .text)
        try values.encode(createdAt, forKey: .createdAt)
    }
}

public struct AccessResponse: Codable, Equatable, Sendable {
    public let id: UUID
    public let accessRequestID: UUID
    public let text: String
    public let settles: Bool
    public let createdAt: Date
    public let readAt: Date?

    public init(id: UUID, accessRequestID: UUID, text: String, settles: Bool, createdAt: Date, readAt: Date? = nil) {
        self.id = id
        self.accessRequestID = accessRequestID
        self.text = text
        self.settles = settles
        self.createdAt = createdAt
        self.readAt = readAt
    }

    enum CodingKeys: String, CodingKey {
        case id, text, settles
        case accessRequestID = "access_request_id"
        case createdAt = "created_at"
        case readAt = "read_at"
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeID(id, forKey: .id)
        try values.encodeID(accessRequestID, forKey: .accessRequestID)
        try values.encode(text, forKey: .text)
        try values.encode(settles, forKey: .settles)
        try values.encode(createdAt, forKey: .createdAt)
        try values.encode(readAt, forKey: .readAt)
    }
}

public struct InboxNavigation: Codable, Equatable, Sendable {
    public enum Screen: String, Codable, Sendable { case agents, task }
    public let screen: Screen
    public let taskID: UUID?

    public init(screen: Screen, taskID: UUID? = nil) {
        self.screen = screen
        self.taskID = taskID
    }

    enum CodingKeys: String, CodingKey {
        case screen
        case taskID = "task_id"
    }
}

/// Wraps the existing operation's request fields and its immutable displayed option.
public struct InboxSolutionCommand: Encodable, Hashable, Sendable {
    public let operation: ContractOperation
    public let path: [String: String]
    public let fields: [String: JSONValue]
    public let binding: SolutionBinding

    public init(_ operation: ContractOperation, id: UUID, requestID: UUID? = nil,
                fields: [String: JSONValue] = [:], binding: SolutionBinding) {
        self.operation = operation
        var path = ["id": id.contractString]
        path["rid"] = requestID?.contractString
        self.path = path
        self.fields = fields
        self.binding = binding
    }

    public func encode(to encoder: any Encoder) throws {
        try fields.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(binding, forKey: .binding)
    }

    enum CodingKeys: String, CodingKey { case binding }
}
