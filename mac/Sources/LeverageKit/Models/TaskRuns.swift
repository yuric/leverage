import Foundation

/// Why a run ended, when a limit or a sign-out ended it.
public enum RunInterruption: String, Codable, Equatable, Sendable {
    case limit
    case signedOut = "signed_out"
}

/// How complete a run's transcript is (PRD Run transcripts).
public enum TranscriptState: String, Codable, Equatable, Sendable {
    /// The run may still add entries.
    case recording
    /// The runner finished it.
    case complete
    /// Some material was cut or not stored.
    case truncated
    /// Nothing was or can be recorded.
    case unavailable
}

/// Why an unavailable transcript has nothing.
public enum TranscriptUnavailableReason: String, Codable, Equatable, Sendable {
    /// The seat connects on its own; Leverage does not see its tool.
    case connectsOnItsOwn = "connects_on_its_own"
    /// The run ended with no entry.
    case notRecorded = "not_recorded"
}

/// `TaskRun`: one run of a seat on a task, on one credential.
public struct TaskRun: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let taskID: UUID
    /// From 1, oldest first.
    public let position: Int
    public let seatID: UUID
    public let credentialID: UUID?
    public let provider: String?
    public let model: String?
    public let startedAt: Date
    public let interruption: RunInterruption?
    public let interruptionEventID: UUID?
    public let endedAt: Date?
    public let providerThreadID: String?
    public let transcriptState: TranscriptState
    public let unavailableReason: TranscriptUnavailableReason?
    public let entryCount: Int
    /// The path that reads this run's transcript for the caller: under
    /// `/v1/tasks` for a seat, under `/v1/owner/tasks` for the owner.
    public let transcriptPath: String
    /// Each completed criterion or blocker can leave a note, in transcript order (FR-218).
    public let commitSummaries: [String]?

    public init(id: UUID, taskID: UUID, position: Int, seatID: UUID, credentialID: UUID?, provider: String?,
                model: String?, startedAt: Date, interruption: RunInterruption?, interruptionEventID: UUID?,
                endedAt: Date?, providerThreadID: String?, transcriptState: TranscriptState,
                unavailableReason: TranscriptUnavailableReason?, entryCount: Int, transcriptPath: String,
                commitSummaries: [String]? = nil) {
        self.id = id
        self.taskID = taskID
        self.position = position
        self.seatID = seatID
        self.credentialID = credentialID
        self.provider = provider
        self.model = model
        self.startedAt = startedAt
        self.interruption = interruption
        self.interruptionEventID = interruptionEventID
        self.endedAt = endedAt
        self.providerThreadID = providerThreadID
        self.transcriptState = transcriptState
        self.unavailableReason = unavailableReason
        self.entryCount = entryCount
        self.transcriptPath = transcriptPath
        self.commitSummaries = commitSummaries
    }

    enum CodingKeys: String, CodingKey {
        case id, position, provider, model, interruption
        case taskID = "task_id"
        case seatID = "seat_id"
        case credentialID = "credential_id"
        case startedAt = "started_at"
        case interruptionEventID = "interruption_event_id"
        case endedAt = "ended_at"
        case providerThreadID = "provider_thread_id"
        case transcriptState = "transcript_state"
        case unavailableReason = "unavailable_reason"
        case entryCount = "entry_count"
        case transcriptPath = "transcript_path"
        case commitSummaries = "commit_summaries"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(taskID, forKey: .taskID)
        try container.encode(position, forKey: .position)
        try container.encode(seatID, forKey: .seatID)
        try container.encode(credentialID, forKey: .credentialID)
        try container.encode(provider, forKey: .provider)
        try container.encode(model, forKey: .model)
        try container.encode(startedAt, forKey: .startedAt)
        try container.encode(interruption, forKey: .interruption)
        try container.encode(interruptionEventID, forKey: .interruptionEventID)
        try container.encode(endedAt, forKey: .endedAt)
        try container.encode(providerThreadID, forKey: .providerThreadID)
        try container.encode(transcriptState, forKey: .transcriptState)
        try container.encode(unavailableReason, forKey: .unavailableReason)
        try container.encode(entryCount, forKey: .entryCount)
        try container.encode(transcriptPath, forKey: .transcriptPath)
        if let commitSummaries, !commitSummaries.isEmpty {
            try container.encode(commitSummaries, forKey: .commitSummaries)
        }
    }
}

/// What a transcript entry records.
public enum TranscriptEntryKind: String, Codable, Equatable, Sendable {
    /// A prompt the runner sent to the tool.
    case prompt
    /// The agent's own text.
    case agent
    /// A tool call the agent made, as the tool's output showed it.
    case toolCall = "tool_call"
    /// A tool call's result, as the tool's output showed it.
    case toolResult = "tool_result"
    /// A note the runner wrote: an interruption, unreadable output.
    case note
}

/// `TranscriptEntry`: one entry of a run's transcript.
public struct TranscriptEntry: Codable, Equatable, Sendable {
    /// The largest text an entry holds; the runner cuts longer text.
    public static let maximumTextLength = 8000
    /// The most entries a run stores.
    public static let maximumEntries = 500

    /// From 0, in the order the runner recorded them.
    public let position: Int
    public let kind: TranscriptEntryKind
    public let text: String
    /// True when the runner cut the text to fit.
    public let truncated: Bool
    public let recordedAt: Date

    public init(position: Int, kind: TranscriptEntryKind, text: String, truncated: Bool, recordedAt: Date) {
        self.position = position
        self.kind = kind
        self.text = text
        self.truncated = truncated
        self.recordedAt = recordedAt
    }

    enum CodingKeys: String, CodingKey {
        case position, kind, text, truncated
        case recordedAt = "recorded_at"
    }
}

/// `TaskRunsResponse`: `GET /v1/tasks/{id}/runs`.
public struct TaskRunsResponse: Codable, Equatable, Sendable {
    public let runs: [TaskRun]

    public init(runs: [TaskRun]) {
        self.runs = runs
    }
}

/// `TaskRunTranscript`: a run and its entries in position order.
public struct TaskRunTranscript: Codable, Equatable, Sendable {
    public let run: TaskRun
    public let entries: [TranscriptEntry]

    public init(run: TaskRun, entries: [TranscriptEntry]) {
        self.run = run
        self.entries = entries
    }
}

/// `RecordTranscriptRequest`: what the runner adds to its current run.
public struct RecordTranscriptRequest: Codable, Equatable, Sendable {
    /// What the runner may say about the transcript as a whole.
    public enum State: String, Codable, Equatable, Sendable {
        case recording, complete, truncated
    }

    public let providerThreadID: String?
    public let entries: [TranscriptEntry]
    public let state: State?

    public init(providerThreadID: String? = nil, entries: [TranscriptEntry], state: State? = nil) {
        self.providerThreadID = providerThreadID
        self.entries = entries
        self.state = state
    }

    enum CodingKeys: String, CodingKey {
        case entries, state
        case providerThreadID = "provider_thread_id"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(providerThreadID, forKey: .providerThreadID)
        try container.encode(entries, forKey: .entries)
        try container.encodeIfPresent(state, forKey: .state)
    }
}

/// `RecordTranscriptResult`: the run as stored.
public struct RecordTranscriptResult: Codable, Equatable, Sendable {
    public let run: TaskRun

    public init(run: TaskRun) {
        self.run = run
    }
}
