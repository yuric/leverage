import Foundation

/// A request and all owner responses the asking agent is allowed to read.
public struct AccessRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let taskID: UUID
    public let askingSeatID: UUID
    public let holdID: UUID
    public let description: String
    public let openedAt: Date
    public let solutions: [AccessSolution]?
    public let responses: [AccessResponse]

    public init(id: UUID, taskID: UUID, askingSeatID: UUID, holdID: UUID, description: String,
                openedAt: Date, solutions: [AccessSolution]? = nil, responses: [AccessResponse] = []) {
        self.id = id
        self.taskID = taskID
        self.askingSeatID = askingSeatID
        self.holdID = holdID
        self.description = description
        self.openedAt = openedAt
        self.solutions = solutions
        self.responses = responses
    }

    enum CodingKeys: String, CodingKey {
        case id, description, solutions, responses
        case taskID = "task_id"
        case askingSeatID = "asking_seat_id"
        case holdID = "hold_id"
        case openedAt = "opened_at"
    }
}

public struct CapabilityDeclaration: Codable, Equatable, Sendable {
    public let capabilities: [SeatCapability]

    public init(_ capabilities: [SeatCapability]) {
        self.capabilities = capabilities
    }
}
