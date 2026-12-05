import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit

/// A builder's briefing lists the task's earlier runs (FR-201): decoded
/// from the optional `previous_runs`, and sent back only when there are any.
@Suite("Briefing previous runs")
struct BriefingPreviousRunsTests {
    static func briefingExample() throws -> [String: JSONValue] {
        try #require(ContractDocument.examples(of: "Briefing").first?.objectValue)
    }

    static func runExample() throws -> JSONValue {
        let transcript = try #require(ContractDocument.examples(of: "TaskRunTranscript").first?.objectValue)
        return try #require(transcript["run"])
    }

    @Test("a briefing without previous_runs has none, and encodes none")
    func absent() throws {
        var fields = try Self.briefingExample()
        fields["previous_runs"] = nil
        let briefing = try LeverageJSON.decoder().decode(
            Briefing.self, from: ContractDocument.data(.object(fields)))
        #expect(briefing.previousRuns.isEmpty)
        let encoded = try JSONDecoder().decode(JSONValue.self, from: LeverageJSON.encoder().encode(briefing))
        #expect(encoded["previous_runs"] == nil)
    }

    @Test("a builder's briefing decodes its previous runs, oldest first, and encodes them back")
    func present() throws {
        var fields = try Self.briefingExample()
        fields["previous_runs"] = .array([try Self.runExample()])
        let briefing = try LeverageJSON.decoder().decode(
            Briefing.self, from: ContractDocument.data(.object(fields)))
        let run = try #require(briefing.previousRuns.first)
        #expect(briefing.previousRuns.count == 1)
        #expect(run.position == 1)
        #expect(run.provider == "claude")
        #expect(run.interruption == .limit)
        #expect(run.transcriptState == .complete)
        #expect(run.transcriptPath.hasSuffix("/transcript"))
        let again = try LeverageJSON.decoder().decode(Briefing.self, from: LeverageJSON.encoder().encode(briefing))
        #expect(again == briefing)
    }

    @Test("a transcript and a record request round-trip with the contract's examples")
    func transcriptShapes() throws {
        let transcript = try #require(ContractDocument.examples(of: "TaskRunTranscript").first)
        let decoded = try LeverageJSON.decoder().decode(TaskRunTranscript.self, from: ContractDocument.data(transcript))
        #expect(decoded.entries.first?.kind == .prompt)
        let request = RecordTranscriptRequest(
            providerThreadID: nil,
            entries: [TranscriptEntry(position: 0, kind: .note, text: "n", truncated: false, recordedAt: Date())],
            state: .truncated)
        let json = try JSONDecoder().decode(JSONValue.self, from: LeverageJSON.encoder().encode(request))
        #expect(json["provider_thread_id"] == nil)
        #expect(json["state"] == .string("truncated"))
    }
}
