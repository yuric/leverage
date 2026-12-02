import Foundation

/// The only attached task fields visible to a seat reading the chat.
public struct ChatTask: Codable, Equatable, Sendable {
    public let title: String
    public let state: TaskState

    public init(title: String, state: TaskState) {
        self.title = title
        self.state = state
    }
}

public struct ChatMessage: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let authorKind: CommentAuthorKind
    public let authorSeatID: UUID?
    public let authorName: String
    public let text: String?
    public let createdAt: Date
    public let attachedTask: ChatTask?
    public let deletedAt: Date?

    public init(id: UUID, authorKind: CommentAuthorKind, authorSeatID: UUID? = nil, authorName: String,
                text: String?, createdAt: Date, attachedTask: ChatTask? = nil, deletedAt: Date? = nil) {
        self.id = id
        self.authorKind = authorKind
        self.authorSeatID = authorSeatID
        self.authorName = authorName
        self.text = text
        self.createdAt = createdAt
        self.attachedTask = attachedTask
        self.deletedAt = deletedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, text
        case authorKind = "author_kind"
        case authorSeatID = "author_seat_id"
        case authorName = "author_name"
        case createdAt = "created_at"
        case attachedTask = "attached_task"
        case deletedAt = "deleted_at"
    }
}

/// The seat read excludes owner-only mention status and receipts.
public struct ChatPage: Codable, Equatable, Sendable {
    public let messages: [ChatMessage]
    public let before: UUID?

    public init(messages: [ChatMessage], before: UUID? = nil) {
        self.messages = messages
        self.before = before
    }
}

public struct OwnerChatMessage: Codable, Equatable, Identifiable, Sendable {
    public let message: ChatMessage
    public let taskID: UUID?
    public let mentions: [OwnerMentionStatus]
    public let outcomes: [MentionEntryOutcome]
    public let replyToMentionID: UUID?
    public let requestedTask: FloorTask?
    public var id: UUID { message.id }

    public init(message: ChatMessage, taskID: UUID? = nil, mentions: [OwnerMentionStatus] = [],
                outcomes: [MentionEntryOutcome] = [], replyToMentionID: UUID? = nil, requestedTask: FloorTask? = nil) {
        self.message = message
        self.taskID = taskID
        self.mentions = mentions
        self.outcomes = outcomes
        self.replyToMentionID = replyToMentionID
        self.requestedTask = requestedTask
    }

    enum CodingKeys: String, CodingKey {
        case message, mentions, outcomes
        case taskID = "task_id"
        case replyToMentionID = "reply_to_mention_id"
        case requestedTask = "requested_task"
    }
}

public struct OwnerChatPage: Codable, Equatable, Sendable {
    public let messages: [OwnerChatMessage]
    public let before: UUID?

    public init(messages: [OwnerChatMessage], before: UUID? = nil) {
        self.messages = messages
        self.before = before
    }
}

/// A task request chooses a project explicitly, including no project.
public struct NewTaskRequest: Codable, Equatable, Sendable {
    public let projectID: UUID?

    public init(projectID: UUID?) {
        self.projectID = projectID
    }

    enum CodingKeys: String, CodingKey { case projectID = "project_id" }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeID(projectID, forKey: .projectID)
    }
}

public struct PostChatMessageRequest: Encodable, Equatable, Sendable {
    public let text: String
    public let taskID: UUID?
    public let mentionedSeatIDs: [UUID]
    public let delegate: Bool
    public let newTaskRequest: NewTaskRequest?

    public init(text: String, taskID: UUID? = nil, mentionedSeatIDs: [UUID] = [], delegate: Bool = false,
                newTaskRequest: NewTaskRequest? = nil) {
        self.text = text
        self.taskID = taskID
        self.mentionedSeatIDs = mentionedSeatIDs
        self.delegate = delegate
        self.newTaskRequest = newTaskRequest
    }

    enum CodingKeys: String, CodingKey {
        case text, delegate
        case taskID = "task_id"
        case mentionedSeatIDs = "mentioned_seat_ids"
        case newTaskRequest = "new_task_request"
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(text, forKey: .text)
        try fields.encodeIfPresent(taskID?.contractString, forKey: .taskID)
        try fields.encode(mentionedSeatIDs.map(\.contractString), forKey: .mentionedSeatIDs)
        try fields.encode(delegate, forKey: .delegate)
        try fields.encodeIfPresent(newTaskRequest, forKey: .newTaskRequest)
    }
}

public struct ChatPosted: Decodable, Equatable, Sendable {
    public let messageID: UUID
    public let mentionIDs: [UUID]

    public init(messageID: UUID, mentionIDs: [UUID]) {
        self.messageID = messageID
        self.mentionIDs = mentionIDs
    }

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case mentionIDs = "mention_ids"
    }
}

public struct TaskDelegation: Codable, Equatable, Sendable {
    public let seat: NamedSeat?
    public let waiting: Bool
    public let canClear: Bool
    /// Present when the task page offers Delegate.
    public let choices: [NamedSeat]?

    public init(seat: NamedSeat? = nil, waiting: Bool = false, canClear: Bool, choices: [NamedSeat]? = nil) {
        self.seat = seat
        self.waiting = waiting
        self.canClear = canClear
        self.choices = choices
    }

    enum CodingKeys: String, CodingKey {
        case seat, waiting, choices
        case canClear = "can_clear"
    }
}

public struct SetDelegateRequest: Encodable, Sendable {
    public let seatID: UUID

    public init(seatID: UUID) { self.seatID = seatID }

    enum CodingKeys: String, CodingKey { case seatID = "delegate_seat_id" }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeID(seatID, forKey: .seatID)
    }
}

public struct ReplyToAgentMentionRequest: Encodable, Sendable {
    public let text: String
    public let binding: SolutionBinding?

    public init(text: String, binding: SolutionBinding?) {
        self.text = text
        self.binding = binding
    }
}

public struct DismissAgentMentionRequest: Encodable, Sendable {
    public let binding: SolutionBinding?

    public init(binding: SolutionBinding?) { self.binding = binding }
}
