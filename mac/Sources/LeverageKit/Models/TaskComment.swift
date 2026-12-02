import Foundation

/// A comment in an owner's task page or a worker's briefing.
public struct TaskComment: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let taskID: UUID
    public let authorKind: CommentAuthorKind
    public let authorSeatID: UUID?
    public let text: String
    public let createdAt: Date
    public var mentionIDs: [UUID] { storedMentionIDs ?? [] }
    private let storedMentionIDs: [UUID]?

    public init(id: UUID, taskID: UUID, authorKind: CommentAuthorKind, authorSeatID: UUID?,
                text: String, createdAt: Date, mentionIDs: [UUID] = []) {
        self.id = id
        self.taskID = taskID
        self.authorKind = authorKind
        self.authorSeatID = authorSeatID
        self.text = text
        self.createdAt = createdAt
        self.storedMentionIDs = mentionIDs.isEmpty ? nil : mentionIDs
    }

    enum CodingKeys: String, CodingKey {
        case id, text
        case taskID = "task_id"
        case authorKind = "author_kind"
        case authorSeatID = "author_seat_id"
        case createdAt = "created_at"
        case storedMentionIDs = "mention_ids"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(taskID, forKey: .taskID)
        try container.encode(authorKind, forKey: .authorKind)
        try container.encode(authorSeatID, forKey: .authorSeatID)
        try container.encode(text, forKey: .text)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(storedMentionIDs?.map(\.contractString), forKey: .storedMentionIDs)
    }
}

public struct AddCommentRequest: Codable, Equatable, Sendable {
    public static let textLimit = 4_000

    public let text: String

    public var mentionedSeatIDs: [UUID] { storedMentionedSeatIDs ?? [] }
    private let storedMentionedSeatIDs: [UUID]?
    public let binding: SolutionBinding?

    public init(text: String, mentionedSeatIDs: [UUID] = [], binding: SolutionBinding? = nil) {
        self.text = text
        self.storedMentionedSeatIDs = mentionedSeatIDs.isEmpty ? nil : mentionedSeatIDs
        self.binding = binding
    }

    enum CodingKeys: String, CodingKey {
        case text, binding
        case storedMentionedSeatIDs = "mentioned_seat_ids"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encodeIfPresent(storedMentionedSeatIDs?.map(\.contractString), forKey: .storedMentionedSeatIDs)
        try container.encodeIfPresent(binding, forKey: .binding)
    }
}

/// A receipt identifies the comment. Read its text from the task page or briefing.
public struct AddCommentResult: Codable, Equatable, Sendable {
    public let commentID: UUID

    public var mentionIDs: [UUID] { storedMentionIDs ?? [] }
    private let storedMentionIDs: [UUID]?

    public init(commentID: UUID, mentionIDs: [UUID] = []) {
        self.commentID = commentID
        self.storedMentionIDs = mentionIDs.isEmpty ? nil : mentionIDs
    }

    enum CodingKeys: String, CodingKey {
        case commentID = "comment_id"
        case storedMentionIDs = "mention_ids"
    }
}
