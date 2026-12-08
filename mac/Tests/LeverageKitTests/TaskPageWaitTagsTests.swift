import Foundation
import LeverageKit
import Testing

@Suite("TaskPage wait_tags_offered")
struct TaskPageWaitTagsTests {
    private func decoded(offered: Bool?) throws -> TaskPage {
        let page = TaskPage(
            task: TaskSummary(id: UUID(), title: "Task", state: .backlog), reviewerSeatExists: true, asOfSeq: 1)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try #require(try JSONSerialization.jsonObject(with: encoder.encode(page)) as? [String: Any])
        object.removeValue(forKey: "wait_tags_offered")
        if let offered { object["wait_tags_offered"] = offered }
        return try LeverageJSON.decoder().decode(TaskPage.self, from: JSONSerialization.data(withJSONObject: object))
    }

    @Test("an absent flag is false, and a sent flag is read")
    func flag() throws {
        #expect(try decoded(offered: nil).waitTagsOffered == false)
        #expect(try decoded(offered: false).waitTagsOffered == false)
        #expect(try decoded(offered: true).waitTagsOffered == true)
    }
}
