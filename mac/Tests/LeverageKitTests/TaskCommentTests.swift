import Foundation
import Testing
@testable import LeverageKit

struct TaskCommentTests {
    @Test("The comment composer uses the same length limit as the interface")
    func requestLength() {
        let schema = ContractDocument.schema("AddCommentRequest")
        #expect(schema?["properties"]?["text"]?["maxLength"]?.intValue == AddCommentRequest.textLimit)
    }

    @Test("The task page and briefing retain comment content, attribution and time",
          arguments: ["TaskPage", "Briefing"])
    func readIncludesComments(component: String) throws {
        var example = try #require(ContractDocument.examples(of: component).first?.objectValue)
        let comment: JSONValue = .object([
            "id": .string("00000000-0000-4000-8000-000000000001"),
            "task_id": .string("00000000-0000-4000-8000-000000000002"),
            "author_kind": .string("seat"),
            "author_seat_id": .string("00000000-0000-4000-8000-000000000003"),
            "text": .string("A sample comment."),
            "created_at": .string("2026-01-01T00:00:00Z"),
        ])
        example["comments"] = .array([comment])
        let data = try ContractDocument.data(.object(example))
        let written: Data
        switch component {
        case "TaskPage":
            let page = try LeverageJSON.decoder().decode(TaskPage.self, from: data)
            written = try LeverageJSON.encoder().encode(page)
        default:
            let briefing = try LeverageJSON.decoder().decode(Briefing.self, from: data)
            written = try LeverageJSON.encoder().encode(briefing)
        }
        let comments = try JSONDecoder().decode(JSONValue.self, from: written)["comments"]?.arrayValue
        let actual = try #require(comments?.first)
        #expect(actual["text"] == comment["text"])
        #expect(actual["author_kind"] == comment["author_kind"])
        #expect(actual["author_seat_id"] == comment["author_seat_id"])
        #expect(actual["created_at"]?.stringValue.flatMap(LeverageJSON.date(from:))
                == comment["created_at"]?.stringValue.flatMap(LeverageJSON.date(from:)))
    }
}
