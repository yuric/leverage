import LeverageKit

/// The owner-facing sentences of the Runs list and the transcript sheet
/// (FR-203, FR-204). A sentence with a `{name}` in it is filled in by `filled(_:)`.
enum RunTranscriptCopy: OwnerFacingCopy {
    case runs, runTitle, defaultModel, unknownProvider
    case endedAtLimit, endedSignedOut, ended, inProgress
    case recording, complete, truncated, unavailableConnectsOnItsOwn, unavailableNotRecorded
    case transcript, transcriptOfRun, close, loading, noEntries
    case providerThread, cut
    case kindPrompt, kindAgent, kindToolCall, kindToolResult, kindNote
    case transcriptButtonLabel

    var text: String {
        switch self {
        case .runs: "Runs"
        case .runTitle: "Run {number} · {provider} · {model}"
        case .defaultModel: "Default model"
        case .unknownProvider: "Unknown provider"
        case .endedAtLimit: "Stopped at a limit"
        case .endedSignedOut: "Signed out"
        case .ended: "Ended"
        case .inProgress: "In progress"
        case .recording: "Recording"
        case .complete: "Complete"
        case .truncated: "Part of this transcript was cut or not stored."
        case .unavailableConnectsOnItsOwn: "The agent connects on its own, so Leverage could not record it."
        case .unavailableNotRecorded: "Nothing was recorded for this run."
        case .transcript: "Transcript"
        case .transcriptOfRun: "Transcript of run {number}"
        case .close: "Close"
        case .loading: "Loading the transcript…"
        case .noEntries: "There are no entries."
        case .providerThread: "Provider thread: {id}"
        case .cut: "(cut)"
        case .kindPrompt: "Prompt"
        case .kindAgent: "Agent"
        case .kindToolCall: "Tool call"
        case .kindToolResult: "Tool result"
        case .kindNote: "Note"
        case .transcriptButtonLabel: "Open the transcript of run {number}"
        }
    }

    static func kind(_ kind: TranscriptEntryKind) -> RunTranscriptCopy {
        switch kind {
        case .prompt: .kindPrompt
        case .agent: .kindAgent
        case .toolCall: .kindToolCall
        case .toolResult: .kindToolResult
        case .note: .kindNote
        }
    }
}
