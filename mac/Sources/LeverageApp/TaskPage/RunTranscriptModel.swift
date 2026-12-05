import Foundation
import LeverageKit
import Observation

/// One run as a row of the Runs list (FR-203, FR-204).
struct RunRow: Identifiable, Equatable, Sendable {
    let run: TaskRun
    var id: UUID { run.id }
    let title: String
    let ending: String
    /// The transcript's state in plain words; for an unavailable one, its reason.
    let transcriptText: String

    init(_ run: TaskRun) {
        self.run = run
        title = RunTranscriptCopy.runTitle.filled([
            "number": String(run.position), "provider": Self.providerName(run.provider),
            "model": run.model ?? RunTranscriptCopy.defaultModel.text,
        ])
        ending = Self.ending(run).text
        transcriptText = Self.transcriptWords(run)
    }

    static func providerName(_ id: String?) -> String {
        guard let id else { return RunTranscriptCopy.unknownProvider.text }
        return Provider(rawValue: id).map(ProviderNames.name) ?? id
    }

    private static func ending(_ run: TaskRun) -> RunTranscriptCopy {
        switch run.interruption {
        case .limit: .endedAtLimit
        case .signedOut: .endedSignedOut
        case nil: run.endedAt == nil ? .inProgress : .ended
        }
    }

    static func transcriptWords(_ run: TaskRun) -> String {
        switch run.transcriptState {
        case .recording: RunTranscriptCopy.recording.text
        case .complete: RunTranscriptCopy.complete.text
        case .truncated: RunTranscriptCopy.truncated.text
        case .unavailable:
            switch run.unavailableReason {
            case .connectsOnItsOwn: RunTranscriptCopy.unavailableConnectsOnItsOwn.text
            case .notRecorded, nil: RunTranscriptCopy.unavailableNotRecorded.text
            }
        }
    }
}

/// One entry of the transcript sheet.
struct TranscriptRow: Identifiable, Equatable, Sendable {
    let id: Int
    let kind: String
    let text: String
    let isCut: Bool
}

/// The sheet that shows one run's transcript. It reads it when it opens, and
/// Try again reads it again.
@MainActor
@Observable
final class RunTranscriptModel {
    enum State: Equatable, Sendable {
        case loading
        case loaded
        case failed(ShellCopy)
    }

    private(set) var state: State = .loading
    private(set) var rows: [TranscriptRow] = []
    private(set) var stateLine: String
    private(set) var threadLine: String?
    let run: TaskRun

    @ObservationIgnored private let api: any OwnerAPI

    var title: String { RunTranscriptCopy.transcriptOfRun.filled(["number": String(run.position)]) }

    init(run: TaskRun, api: any OwnerAPI) {
        self.run = run
        self.api = api
        stateLine = RunRow.transcriptWords(run)
        threadLine = Self.threadLine(run)
    }

    func load() async {
        state = .loading
        do {
            let read = try await api.taskRunTranscript(taskID: run.taskID, runID: run.id)
            stateLine = RunRow.transcriptWords(read.run)
            threadLine = Self.threadLine(read.run)
            rows = read.entries.sorted { $0.position < $1.position }.map {
                TranscriptRow(
                    id: $0.position, kind: RunTranscriptCopy.kind($0.kind).text, text: $0.text, isCut: $0.truncated)
            }
            state = .loaded
        } catch is CancellationError {
            return
        } catch {
            state = .failed(ShellCopy.sentence(for: error))
        }
    }

    private static func threadLine(_ run: TaskRun) -> String? {
        guard let id = run.providerThreadID, !id.isEmpty else { return nil }
        return RunTranscriptCopy.providerThread.filled(["id": id])
    }
}
