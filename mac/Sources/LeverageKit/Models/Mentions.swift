import Foundation

/// A reply names one alias or one seat by id (FR-154).
public enum MentionTarget: Codable, Equatable, Sendable {
    case alias(MentionAlias)
    case seat(UUID)

    private enum CodingKeys: String, CodingKey {
        case alias
        case seatID = "seat_id"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.alias) != container.contains(.seatID) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "A mention requires one alias or one seat id."))
        }
        if container.contains(.alias) {
            self = .alias(try container.decode(MentionAlias.self, forKey: .alias))
        } else {
            self = .seat(try container.decode(UUID.self, forKey: .seatID))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .alias(let alias): try container.encode(alias, forKey: .alias)
        case .seat(let id): try container.encodeID(id, forKey: .seatID)
        }
    }
}

/// The only task fields a mention's provider run can propose (FR-131).
public struct NewTaskProposal: Codable, Equatable, Sendable {
    public let title: String
    public let details: String
    public let criteria: [CriterionInput]
}

/// The structured output the runner reads before it makes any API call.
public struct MentionRunOutput: Decodable, Equatable, Sendable {
    public let text: String
    public let mentions: [MentionTarget]?
    public let proposal: NewTaskProposal?
}

public struct MentionReplyRequest: Encodable, Equatable, Sendable {
    public let attemptID: UUID
    public let text: String
    public let mentions: [MentionTarget]
    public let newTaskID: UUID?

    public init(attemptID: UUID, text: String, mentions: [MentionTarget] = [], newTaskID: UUID? = nil) {
        self.attemptID = attemptID
        self.text = text
        self.mentions = mentions
        self.newTaskID = newTaskID
    }

    enum CodingKeys: String, CodingKey {
        case attemptID = "attempt_id"
        case text, mentions
        case newTaskID = "new_task_id"
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeID(attemptID, forKey: .attemptID)
        try fields.encode(text, forKey: .text)
        try fields.encode(mentions, forKey: .mentions)
        try fields.encodeIfPresent(newTaskID?.contractString, forKey: .newTaskID)
    }
}

public struct AccessRequested: Codable, Equatable, Sendable {
    public let accessRequestID: UUID
    public let holdID: UUID
    public let askingSeatID: UUID

    enum CodingKeys: String, CodingKey {
        case accessRequestID = "access_request_id"
        case holdID = "hold_id"
        case askingSeatID = "asking_seat_id"
    }
}

public struct MentionStartResult: Decodable, Equatable, Sendable {
    public let attemptID: UUID
    public let endsAt: Date

    public init(attemptID: UUID, endsAt: Date) {
        self.attemptID = attemptID
        self.endsAt = endsAt
    }

    enum CodingKeys: String, CodingKey {
        case attemptID = "attempt_id"
        case endsAt = "ends_at"
    }
}

public struct MentionReplyResult: Decodable, Equatable, Sendable {
    public let replyID: UUID
    public let outcomes: [MentionEntryOutcome]

    public init(replyID: UUID, outcomes: [MentionEntryOutcome]) {
        self.replyID = replyID
        self.outcomes = outcomes
    }

    enum CodingKeys: String, CodingKey {
        case replyID = "reply_id"
        case outcomes
    }
}

public struct MentionEntryOutcome: Codable, Equatable, Sendable {
    public let target: MentionTarget
    public let outcome: MentionEntryDisposition
    public let mentionID: UUID?

    public init(target: MentionTarget, outcome: MentionEntryDisposition, mentionID: UUID? = nil) {
        self.target = target
        self.outcome = outcome
        self.mentionID = mentionID
    }

    enum CodingKeys: String, CodingKey {
        case target, outcome
        case mentionID = "mention_id"
    }
}

public struct MentionOpening: Codable, Equatable, Sendable {
    public let id: UUID
    public let authorKind: CommentAuthorKind
    public let authorSeatID: UUID?
    public let authorName: String
    public let text: String
    public let attachedTask: ChatTask?

    public init(id: UUID, authorKind: CommentAuthorKind, authorSeatID: UUID? = nil, authorName: String,
                text: String, attachedTask: ChatTask? = nil) {
        self.id = id
        self.authorKind = authorKind
        self.authorSeatID = authorSeatID
        self.authorName = authorName
        self.text = text
        self.attachedTask = attachedTask
    }

    enum CodingKeys: String, CodingKey {
        case id, text
        case authorKind = "author_kind"
        case authorSeatID = "author_seat_id"
        case authorName = "author_name"
        case attachedTask = "attached_task"
    }
}

public struct MentionTaskContent: Codable, Equatable, Sendable {
    public let contract: BriefingContract
    public let comments: [TaskComment]
    public let workReference: String?

    enum CodingKeys: String, CodingKey {
        case contract, comments
        case workReference = "work_reference"
    }
}

/// Only the material authorized by the current attempt.
public struct MentionMaterial: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case chat, task, agent }

    public let kind: Kind
    public let attemptID: UUID
    public let aliases: [MentionAlias]
    public let enabledSeats: [NamedSeat]
    public let taskRequest: NewTaskRequest?
    public let requestedTaskID: UUID?
    public let openingMessage: MentionOpening
    public let previous: [ChatMessage]?
    public let material: MentionTaskContent?

    public init(kind: Kind, attemptID: UUID, aliases: [MentionAlias], enabledSeats: [NamedSeat] = [],
                taskRequest: NewTaskRequest? = nil, openingMessage: MentionOpening,
                previous: [ChatMessage]? = nil, material: MentionTaskContent? = nil, requestedTaskID: UUID? = nil) {
        self.kind = kind
        self.attemptID = attemptID
        self.aliases = aliases
        self.enabledSeats = enabledSeats
        self.taskRequest = taskRequest
        self.requestedTaskID = requestedTaskID
        self.openingMessage = openingMessage
        self.previous = previous
        self.material = material
    }

    enum CodingKeys: String, CodingKey {
        case kind, aliases, previous, material
        case attemptID = "attempt_id"
        case enabledSeats = "enabled_seats"
        case taskRequest = "task_request"
        case requestedTaskID = "requested_task_id"
        case openingMessage = "opening_message"
    }
}

/// The open attempt whose run failed or returned nothing the seat can post (FR-128).
public struct MentionFailRequest: Encodable, Equatable, Sendable {
    public let attemptID: UUID

    public init(attemptID: UUID) {
        self.attemptID = attemptID
    }

    enum CodingKeys: String, CodingKey {
        case attemptID = "attempt_id"
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeID(attemptID, forKey: .attemptID)
    }
}

public struct MentionCostRequest: Encodable, Equatable, Sendable {
    public let attemptID: UUID
    public let tokens: Int
    public let spend: Decimal
    public let runCeilingReached: Bool?

    public init(attemptID: UUID, tokens: Int, spend: Decimal, runCeilingReached: Bool = false) {
        self.attemptID = attemptID
        self.tokens = tokens
        self.spend = spend
        self.runCeilingReached = runCeilingReached ? true : nil
    }

    enum CodingKeys: String, CodingKey {
        case tokens, spend
        case attemptID = "attempt_id"
        case runCeilingReached = "run_ceiling_reached"
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeID(attemptID, forKey: .attemptID)
        try fields.encode(tokens, forKey: .tokens)
        try fields.encode(spend, forKey: .spend)
        try fields.encodeIfPresent(runCeilingReached, forKey: .runCeilingReached)
    }
}

public struct OwnerMentionStatus: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let seatID: UUID?
    public let seatName: String?
    public let state: MentionState
    public let openedAt: Date
    public let closedAt: Date?
    public let ending: MentionAttemptEnding?
    public let latestAttemptID: UUID?
    public let agentState: FloorState?
    public let canReply: Bool
    public let canAskAgain: Bool

    public init(id: UUID, seatID: UUID?, state: MentionState, openedAt: Date, closedAt: Date? = nil,
                ending: MentionAttemptEnding? = nil, agentState: FloorState? = nil,
                canReply: Bool, canAskAgain: Bool = false, seatName: String? = nil, latestAttemptID: UUID? = nil) {
        self.id = id
        self.seatID = seatID
        self.seatName = seatName
        self.state = state
        self.openedAt = openedAt
        self.closedAt = closedAt
        self.ending = ending
        self.latestAttemptID = latestAttemptID
        self.agentState = agentState
        self.canReply = canReply
        self.canAskAgain = canAskAgain
    }

    enum CodingKeys: String, CodingKey {
        case id, state, ending
        case seatID = "seat_id"
        case seatName = "seat_name"
        case openedAt = "opened_at"
        case closedAt = "closed_at"
        case latestAttemptID = "latest_attempt_id"
        case agentState = "agent_state"
        case canReply = "can_reply"
        case canAskAgain = "can_ask_again"
    }
}

public struct OwnerMentionEntry: Codable, Equatable, Identifiable, Sendable {
    public let mentionID: UUID
    public let source: MentionSource
    public let sourceID: UUID
    public let taskID: UUID?
    public let text: String
    public let openedAt: Date
    public var id: UUID { mentionID }

    public init(mentionID: UUID, source: MentionSource, sourceID: UUID, taskID: UUID? = nil,
                text: String, openedAt: Date) {
        self.mentionID = mentionID
        self.source = source
        self.sourceID = sourceID
        self.taskID = taskID
        self.text = text
        self.openedAt = openedAt
    }

    enum CodingKeys: String, CodingKey {
        case source, text
        case mentionID = "mention_id"
        case sourceID = "source_id"
        case taskID = "task_id"
        case openedAt = "opened_at"
    }
}
