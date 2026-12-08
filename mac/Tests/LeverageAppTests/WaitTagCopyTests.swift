import Foundation
import LeverageKit
import Testing

@testable import LeverageApp

/// How a Wait tag reads (FR-222, FR-223).
@MainActor
@Suite("Wait tag copy")
struct WaitTagCopyTests {
    private let taskID = UUID()

    private func entry(kind: String = "wait", open: Bool = true, title: String = "Write the schema") throws -> OwnerTaskTag {
        try LeverageJSON.decoder().decode(OwnerTaskTag.self, from: Data("""
            {"tag":{"id":"\(UUID())","task_id":"\(taskID)","kind":"\(kind)","target_task_id":"\(UUID())",
            "state":"\(open ? "open" : "resolved")","revision":1,
            "added_by_kind":"owner","added_at":"2026-12-01T00:00:00Z"},
            "related_task":{"title":"\(title)","state":"ready"},
            "source_task":{"title":"Build the page","state":"backlog"}}
            """.utf8))
    }

    @Test("a Wait tag reads Waits for the task, and on that task Comes before the waiting one")
    func labels() throws {
        let wait = try entry()
        #expect(TaskTagCopy.label(kind: .wait, title: wait.relatedTask?.title, statement: nil) == "Waits for Write the schema")
        #expect(TaskTagCopy.inverse(wait) == "Comes before Build the page")
        #expect(TaskTagCopy.name(.wait) == "Wait")
        #expect(!wait.tag.blocksWork)
        #expect(wait.tag.isWaiting)
    }

    @Test("a card says Waiting for {n} tasks for its open Wait tags only")
    func boardLine() throws {
        var board = BoardTask(task: TaskSummary(id: taskID, title: "Build the page", state: .backlog))
        board.tags = [try entry(), try entry(title: "Pick a font"), try entry(open: false, title: "Done one"), try entry(kind: "warning")]
        let card = BoardCard(task: board, seatNames: [:], reviewerSeatExists: true)
        #expect(card.waitingLine == "Waiting for 2 tasks")
        #expect(card.blockers.isEmpty)
        #expect(card.tagLines.contains("Waits for Pick a font"))
        board.tags = [try entry()]
        #expect(BoardCard(task: board, seatNames: [:], reviewerSeatExists: true).waitingLine == "Waiting for 1 task")
        board.tags = [try entry(open: false)]
        #expect(BoardCard(task: board, seatNames: [:], reviewerSeatExists: true).waitingLine == nil)
    }
}
