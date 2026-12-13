import Foundation
import LeverageKit
import Testing

@Suite("TaskPage runs")
struct TaskPageRunsTests {
    private func run(position: Int = 1) -> TaskRun {
        TaskRun(
            id: UUID(), taskID: UUID(), position: position, seatID: UUID(), credentialID: nil, provider: "claude",
            model: nil, startedAt: Date(timeIntervalSince1970: 1_780_000_000), interruption: nil,
            interruptionEventID: nil, endedAt: nil, providerThreadID: nil, transcriptState: .recording,
            unavailableReason: nil, entryCount: 0, transcriptPath: "/v1/owner/tasks/x/runs/y/transcript")
    }

    private func json(_ page: TaskPage) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(page)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("a page decodes its runs, oldest first as sent")
    func withRuns() throws {
        let page = TaskPage(
            task: TaskSummary(id: UUID(), title: "Task", state: .working), reviewerSeatExists: true, asOfSeq: 1,
            runs: [run(position: 1), run(position: 2)])
        let object = try json(page)
        #expect((object["runs"] as? [Any])?.count == 2)
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try LeverageJSON.decoder().decode(TaskPage.self, from: data)
        #expect(decoded.runs.map(\.position) == [1, 2])
    }

    @Test("Run summaries round-trip in transcript order and are absent when empty")
    func runNotes() throws {
        let notes = ["Ready to commit\n{\"message\":\"Z\"}", "Ready to commit\n{\"message\":\"A\"}"]
        let data = try LeverageJSON.encoder().encode(run())
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(fields["commit_summaries"] == nil)
        for values in [notes, []] {
            fields["commit_summaries"] = values
            let decoded = try LeverageJSON.decoder().decode(TaskRun.self, from: JSONSerialization.data(withJSONObject: fields))
            #expect(decoded.commitSummaries == values)
            let encoded = try LeverageJSON.encoder().encode(decoded)
            let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            #expect(object["commit_summaries"] as? [String] == (values.isEmpty ? nil : values))
        }
    }

    @Test("a page from a server without the runs key has none")
    func withoutRuns() throws {
        let page = TaskPage(
            task: TaskSummary(id: UUID(), title: "Task", state: .working), reviewerSeatExists: true, asOfSeq: 1)
        var object = try json(page)
        object.removeValue(forKey: "runs")
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try LeverageJSON.decoder().decode(TaskPage.self, from: data)
        #expect(decoded.runs.isEmpty)
    }
}
