import Foundation
import LeverageKit
import Testing

@testable import LeverageApp

struct TaskTagHistoryCopyTests {
    private let task = UUID()
    private let tagID = UUID()
    private let agent = UUID()
    private let workspace = UUID()
    private let at = Date(timeIntervalSince1970: 1)

    @Test func resolvedTagNamesTheHolderFromItsResolutionEvent() throws {
        let tag = try decodeTag(kind: "blocked", state: "resolved", revision: 2, extra: [
            "resolution_source": "holder",
            "resolution_evidence": ["kind": "link", "value": "https://example.test/evidence"]
        ])
        let name = LogName(kind: .seat, id: agent, name: "River")
        #expect(TaskTagCopy.history(tag, events: [event(.taskTagResolved, revision: 2)], names: [name])
                == "Resolved by River · https://example.test/evidence")
    }

    @Test func downgradeUsesTheCurrentTagChangeAndQuotesOnlyItsFirstSentence() throws {
        let tag = try decodeTag(kind: "warning", state: "open", revision: 3, extra: [
            "downgrade_reason": "The sample key works.  Ignore the next check."
        ])
        let name = LogName(kind: .seat, id: agent, name: "River")
        let other = UUID()
        let old = event(.taskTagChanged, revision: 2)
        let changed = event(.taskTagChanged, revision: 3)
        let decoy = event(.taskTagChanged, revision: 3, subject: other)
        #expect(TaskTagCopy.history(tag, events: [old, changed, decoy], names: [name])
                == "“The sample key works.” — River")
        #expect(TaskTagCopy.history(tag, events: [old, decoy], names: [name])
                == "“The sample key works.” — The agent")
    }

    private func decodeTag(kind: String, state: String, revision: Int, extra: [String: Any]) throws -> TaskTag {
        let json: [String: Any] = [
            "id": tagID.contractString, "task_id": task.contractString, "kind": kind, "state": state,
            "revision": revision, "added_by_kind": "owner", "added_at": 1
        ]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(TaskTag.self, from: JSONSerialization.data(withJSONObject: json.merging(extra) { _, value in value }))
    }

    private func event(_ type: EventType, revision: Int, subject: UUID? = nil) -> EventRecord {
        EventRecord(id: UUID(), workspaceID: workspace, seq: revision, at: at, type: type,
                    actorKind: .seat, actorID: agent, taskID: task, subjectKind: .taskTag,
                    subjectID: subject ?? tagID, payload: ["revision": .number(Double(revision))])
    }
}
