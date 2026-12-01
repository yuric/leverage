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
