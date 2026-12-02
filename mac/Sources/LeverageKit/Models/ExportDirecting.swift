import Foundation

/// A view and the names and missing labels its filters need in a portable export.
public struct ExportSavedView: Codable, Equatable, Sendable {
    public let view: SavedView
    public let missingLabelIDs: [UUID]?
    public let filterAgents: [Agent]?

    public struct Agent: Codable, Equatable, Sendable {
        public let id: String
        public let name: String
    }

    enum CodingKeys: String, CodingKey {
        case missingLabelIDs = "missing_label_ids", filterAgents = "filter_agents"
    }

    public init(from decoder: any Decoder) throws {
        view = try SavedView(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        missingLabelIDs = try c.decodeIfPresent([UUID].self, forKey: .missingLabelIDs)
        filterAgents = try c.decodeIfPresent([Agent].self, forKey: .filterAgents)
    }

    public func encode(to encoder: any Encoder) throws {
        try view.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let missingLabelIDs { try c.encodeIDs(missingLabelIDs, forKey: .missingLabelIDs) }
        try c.encodeIfPresent(filterAgents, forKey: .filterAgents)
    }
}

/// A retained chat message in the portable export (FR-153).
public struct ExportChatMessage: Codable, Equatable, Sendable {
    public let id: String
    public let authorKind: String
    public let authorSeatID: String?
    public let authorName: String
    public let createdAt: String
    public let text: String
    public let taskID: String?

    enum CodingKeys: String, CodingKey {
        case id, text, authorKind = "author_kind", authorSeatID = "author_seat_id"
        case authorName = "author_name", createdAt = "created_at", taskID = "task_id"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(authorKind, forKey: .authorKind)
        try c.encode(authorSeatID, forKey: .authorSeatID)
        try c.encode(authorName, forKey: .authorName)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(text, forKey: .text)
        try c.encode(taskID, forKey: .taskID)
    }
}

/// Keep tag identifiers, timestamps and historical values as the API wrote them.
public struct ExportTaskTag: Codable, Equatable, Sendable {
    public let id: String
    public let taskID: String
    public let kind: String
    public let targetTaskID: String?
    public let statement: String?
    public let state: String
    public let revision: Int
    public let resolutionSource: String?
    public let resolutionEvidence: Proof?
    public let resolutionEventID: String?
    public let downgradeReason: String?
    public let addedByKind: String
    public let addedBySeatID: String?
    public let addedAt: String

    public struct Proof: Codable, Equatable, Sendable {
        public let kind: String
        public let value: String
    }

    enum CodingKeys: String, CodingKey {
        case id, taskID = "task_id", kind, targetTaskID = "target_task_id", statement, state, revision
        case resolutionSource = "resolution_source", resolutionEvidence = "resolution_evidence"
        case resolutionEventID = "resolution_event_id", downgradeReason = "downgrade_reason"
        case addedByKind = "added_by_kind", addedBySeatID = "added_by_seat_id", addedAt = "added_at"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(taskID, forKey: .taskID)
        try c.encode(kind, forKey: .kind)
        try c.encode(targetTaskID, forKey: .targetTaskID)
        try c.encode(statement, forKey: .statement)
        try c.encode(state, forKey: .state)
        try c.encode(revision, forKey: .revision)
        try c.encode(resolutionSource, forKey: .resolutionSource)
        try c.encode(resolutionEvidence, forKey: .resolutionEvidence)
        try c.encode(resolutionEventID, forKey: .resolutionEventID)
        try c.encode(downgradeReason, forKey: .downgradeReason)
        try c.encode(addedByKind, forKey: .addedByKind)
        try c.encode(addedBySeatID, forKey: .addedBySeatID)
        try c.encode(addedAt, forKey: .addedAt)
    }
}
