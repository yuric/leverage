import Foundation
import Testing
@testable import LeverageKit

struct BoardWorkspaceModelsTests {
    private let taskID = UUID(uuidString: "00000000-0000-4000-8000-0000000000A1")!
    private let seatID = UUID(uuidString: "00000000-0000-4000-8000-0000000000A2")!
    private let labelID = UUID(uuidString: "00000000-0000-4000-8000-0000000000A3")!

    @Test func boardAndTaskPageDecodeLabelsAndTheBoardsAgent() throws {
        let task = TaskSummary(id: taskID, title: "Made-up task", state: .working, builderSeatID: seatID)
        let label = WorkspaceLabel(id: labelID, name: "Design", colour: .purple)
        let date = Date(timeIntervalSince1970: 1_767_225_600)
        let encoder = LeverageJSON.encoder()
        let decoder = LeverageJSON.decoder()
        var wire = try decoder.decode(JSONValue.self, from: encoder.encode(BoardTask(task: task))).objectValue!
        wire["labels"] = try decoder.decode(JSONValue.self, from: encoder.encode([label]))
        wire["agent_id"] = .string(seatID.contractString)
        var summary = try #require(wire["task"]?.objectValue)
        summary["state_changed_at"] = .string("2026-01-01T00:00:00Z")
        wire["task"] = .object(summary)
        let board = try decoder.decode(BoardTask.self, from: encoder.encode(JSONValue.object(wire)))
        #expect(board.labels == [label])
        #expect(board.agentID == seatID)
        #expect(board.task.stateChangedAt == date)

        let old = try decoder.decode(BoardTask.self, from: encoder.encode(BoardTask(task: task)))
        #expect(old.labels.isEmpty)
        #expect(old.agentID == seatID)
        let page = TaskPage(task: task, reviewerSeatExists: false, asOfSeq: 1, labels: [label])
        #expect(try decoder.decode(TaskPage.self, from: encoder.encode(page)).labels == [label])
    }

    @Test func labelDefinitionsUseTheSameCanonicalIDsAsMemberships() throws {
        let label = WorkspaceLabel(id: labelID, name: "Review", colour: .blue)
        let encoded = try LeverageJSON.encoder().encode(label)
        let decoded = try LeverageJSON.decoder().decode(JSONValue.self, from: encoded)
        #expect(decoded["id"] == .string(labelID.contractString))
        #expect(try LeverageJSON.decoder().decode(WorkspaceLabel.self, from: encoded) == label)
    }

    @Test func savingAViewPreservesTheNullDelegateOptionAndWritesStableIDs() throws {
        let filters = ViewFilters(projectIDs: [taskID], agentIDs: [seatID], delegateSeatIDs: [nil, seatID],
                                  states: [.ready, .working], labelIDs: [labelID], priorities: [.high],
                                  waitingOnYou: true, hasOpenBlockedTag: false, minimumHoursInState: 1.5)
        let request = SaveViewRequest(id: taskID, name: "Small list", position: 2, filters: filters,
                                      layout: .list, grouping: .label, sorting: .lastChange)
        let encoder = LeverageJSON.encoder()
        let decoder = LeverageJSON.decoder()
        let sent = try decoder.decode(JSONValue.self, from: encoder.encode(request))
        #expect(sent["id"] == .string(taskID.contractString))
        #expect(sent["filters"]?["delegate_seat_ids"] == .array([.null, .string(seatID.contractString)]))
        #expect(sent["filters"]?["has_open_blocked_tag"] == .bool(false))
        #expect(try decoder.decode(SaveViewRequest.self, from: encoder.encode(request)) == request)
        #expect(try decoder.decode(ViewFilters.self, from: Data("{}".utf8)) == ViewFilters())

        let addTask = AddTaskRequest(title: "Made-up task", labelIDs: [labelID])
        let draft = try decoder.decode(JSONValue.self, from: encoder.encode(addTask))
        #expect(draft["label_ids"] == .array([.string(labelID.contractString)]))
    }
}
