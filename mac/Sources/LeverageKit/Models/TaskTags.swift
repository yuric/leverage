import Foundation

public struct TagTask: Codable, Equatable, Sendable {
    public let title: String
    public let state: TaskState
}

public struct TaskTag: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let taskID: UUID
    public let kind: TagKind
    public let targetTaskID: UUID?
    public let statement: String?
    public let state: TagState
    public let revision: Int
    public let resolutionSource: TagResolutionSource?
    public let resolutionEvidence: EvidenceInput?
    public let resolutionEventID: UUID?
    public let downgradeReason: String?
    public let addedByKind: ActorKind
    public let addedBySeatID: UUID?
    public let addedAt: Date

    public var blocksWork: Bool { kind == .blocked && state == .open }
    /// An open Wait tag keeps the task from being offered (FR-223); it never blocks work.
    public var isWaiting: Bool { kind == .wait && state == .open }

    enum CodingKeys: String, CodingKey {
        case id, kind, statement, state, revision
        case taskID = "task_id", targetTaskID = "target_task_id"
        case resolutionSource = "resolution_source", resolutionEvidence = "resolution_evidence"
        case resolutionEventID = "resolution_event_id", downgradeReason = "downgrade_reason"
        case addedByKind = "added_by_kind", addedBySeatID = "added_by_seat_id", addedAt = "added_at"
    }
}

public struct OwnerTaskTag: Codable, Identifiable, Equatable, Sendable {
    public let tag: TaskTag
    public let relatedTask: TagTask?
    public let sourceTask: TagTask
    public var id: UUID { tag.id }

    enum CodingKeys: String, CodingKey {
        case tag, relatedTask = "related_task", sourceTask = "source_task"
    }
}

public struct BriefingTag: Codable, Equatable, Sendable {
    public let tag: TaskTag
    public let relatedTask: TagTask?
    public let workReference: String?
    public let lastHandoffNote: String?

    enum CodingKeys: String, CodingKey {
        case tag, relatedTask = "related_task", workReference = "work_reference", lastHandoffNote = "last_handoff_note"
    }
}

/// A new tag, or an existing revision kept by Edit contract.
public struct ContractTag: Codable, Equatable, Sendable {
    public var kind: TagKind
    public let targetTaskID: UUID?
    public let statement: String?
    public let id: UUID?
    public let revision: Int?

    public init(kind: TagKind, targetTaskID: UUID) {
        self.kind = kind
        self.targetTaskID = targetTaskID
        statement = nil
        id = nil
        revision = nil
    }

    public init(kind: TagKind, statement: String) {
        self.kind = kind
        self.statement = statement
        targetTaskID = nil
        id = nil
        revision = nil
    }

    public init(keeping tag: TaskTag) {
        kind = tag.kind
        id = tag.id
        revision = tag.revision
        targetTaskID = nil
        statement = nil
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, revision, statement, targetTaskID = "target_task_id"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        if let targetTaskID { try c.encodeID(targetTaskID, forKey: .targetTaskID) }
        try c.encodeIfPresent(statement, forKey: .statement)
        if let id { try c.encodeID(id, forKey: .id) }
        try c.encodeIfPresent(revision, forKey: .revision)
    }
}

public enum OwnerTagAction: Encodable, Equatable, Sendable {
    case add(ContractTag)
    case change(UUID, revision: Int, kind: TagKind)
    case resolve(UUID, revision: Int)
    case remove(UUID, revision: Int)
    case offerAgain([UUID])

    public var operation: ContractOperation {
        switch self {
        case .add: .addTag
        case .change: .changeTag
        case .resolve: .resolveTaskTag
        case .remove: .removeTag
        case .offerAgain: .offerBlockedTaskAgain
        }
    }

    public func path(taskID: UUID) -> [String: String] {
        var path = ["id": taskID.contractString]
        switch self {
        case .change(let id, _, _), .resolve(let id, _), .remove(let id, _): path["tid"] = id.contractString
        case .add, .offerAgain: break
        }
        return path
    }

    enum CodingKeys: String, CodingKey { case kind, revision, seatIDs = "seat_ids" }

    public func encode(to encoder: any Encoder) throws {
        if case .add(let tag) = self { return try tag.encode(to: encoder) }
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .change(_, let revision, let kind):
            try c.encode(revision, forKey: .revision)
            try c.encode(kind, forKey: .kind)
        case .resolve(_, let revision), .remove(_, let revision):
            try c.encode(revision, forKey: .revision)
        case .offerAgain(let seats): try c.encodeIDs(seats, forKey: .seatIDs)
        case .add: break
        }
    }
}

public enum HolderTagAction: Encodable, Sendable {
    case resolve(revision: Int, evidence: EvidenceInput)
    case downgrade(revision: Int, reason: String)

    public var operation: ContractOperation {
        switch self { case .resolve: .resolveTag; case .downgrade: .downgradeTag }
    }

    enum CodingKeys: String, CodingKey { case revision, evidence, reason }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .resolve(let revision, let evidence):
            try c.encode(revision, forKey: .revision)
            try c.encode(evidence, forKey: .evidence)
        case .downgrade(let revision, let reason):
            try c.encode(revision, forKey: .revision)
            try c.encode(reason, forKey: .reason)
        }
    }
}
