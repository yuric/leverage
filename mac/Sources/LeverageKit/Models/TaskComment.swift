import Foundation

/// A comment in an owner's task page or a worker's briefing.
public struct TaskComment: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let taskID: UUID
    public let authorKind: CommentAuthorKind
    public let authorSeatID: UUID?
    public let text: String
    public let createdAt: Date

    public init(id: UUID, taskID: UUID, authorKind: CommentAuthorKind, authorSeatID: UUID?,
                text: String, createdAt: Date) {
        self.id = id
        self.taskID = taskID
        self.authorKind = authorKind
        self.authorSeatID = authorSeatID
        self.text = text
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, text
        case taskID = "task_id"
        case authorKind = "author_kind"
        case authorSeatID = "author_seat_id"
        case createdAt = "created_at"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(taskID, forKey: .taskID)
        try container.encode(authorKind, forKey: .authorKind)
        try container.encode(authorSeatID, forKey: .authorSeatID)
        try container.encode(text, forKey: .text)
        try container.encode(createdAt, forKey: .createdAt)
    }
}

public struct AddCommentRequest: Codable, Equatable, Sendable {
    public static let textLimit = 4_000

    public let text: String

    public init(text: String) {
        self.text = text
    }
}

/// A receipt identifies the comment. Read its text from the task page or briefing.
public struct AddCommentResult: Codable, Equatable, Sendable {
    public let commentID: UUID

    public init(commentID: UUID) {
        self.commentID = commentID
    }

    enum CodingKeys: String, CodingKey {
        case commentID = "comment_id"
    }
}
