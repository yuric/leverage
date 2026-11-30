import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

@MainActor
@Suite("Task page comments")
struct TaskPageCommentsTests {
    private let taskID = UUID()
    private let agentID = UUID()

    private func time(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: seconds)
    }

    private func page(
        _ state: TaskState = .working, comments: [TaskComment] = [], questions: [Question] = [],
        inboxItems: [InboxItem] = [], events: [EventRecord] = [], holds: [Hold] = []
    ) -> TaskPage {
        TaskPage(
            task: TaskSummary(id: taskID, title: "Prepare the preview", state: state),
            questions: questions, holds: holds, inboxItems: inboxItems, events: events,
            names: [LogName(kind: .seat, id: agentID, name: "Example agent")],
            reviewerSeatExists: true, asOfSeq: 10, comments: comments)
    }

    private func loaded(_ page: TaskPage) async -> (TaskPageModel, FakeOwnerAPI) {
        let owner = FakeOwnerAPI()
        owner.script { $0.task = { _ in page } }
        let model = TaskPageModel(taskID: taskID, api: owner, noteRead: { _ in })
        await model.load()
        return (model, owner)
    }

    private func ownerRequest(for question: Question, state: InboxState = .open, holdID: UUID? = nil) -> InboxItem {
        InboxItem(
            id: UUID(), kind: .questionPassedOn, aboutKind: .task, aboutID: taskID, holdID: holdID,
            choices: [.answer], facts: ["question_id": .string(question.id.contractString)],
            state: state, openedAt: question.askedAt, openedSeq: 1)
    }

    @Test("The Comments view opens first and places a question and its linked answer at their own times")
    func chronology() async {
        let question = Question(
            id: UUID(), taskID: taskID, askingSeatID: agentID, text: "Use which preview?", assumption: "",
            blocking: true, outcome: .answered, answer: "Use the latest.",
            basis: .owner, answeredByKind: .owner, askedAt: time(10), answeredAt: time(30))
        let earlier = TaskComment(
            id: UUID(), taskID: taskID, authorKind: .owner, authorSeatID: nil,
            text: "The preview is ready.", createdAt: time(5))
        let later = TaskComment(
            id: UUID(), taskID: taskID, authorKind: .seat, authorSeatID: agentID, text: "I found two.",
            createdAt: time(20))
        let (model, _) = await loaded(page(comments: [later, earlier], questions: [question]))

        #expect(model.selectedHistory == .comments)
        #expect(model.thread.map(\.id) == [.comment(earlier.id), .question(question.id), .comment(later.id), .answer(question.id)])
        #expect(model.thread.map(\.text) == [earlier.text, question.text, later.text, "Use the latest."])
        #expect(model.thread.map(\.author) == ["You", "Example agent", "Example agent", "You"])
        #expect(model.thread.map(\.at) == [time(5), time(10), time(20), time(30)])
        #expect(model.thread.map(\.questionText) == [nil, nil, nil, question.text])
    }

    @Test("A comment can be added in every task state, with the same request and key after a timeout")
    func addComment() async throws {
        for state in TaskState.allCases {
            let (model, owner) = await loaded(page(state))
            model.commentText = " \n "
            #expect(!model.canAddComment)
            await model.addComment()
            #expect(owner.calls.map(\.operation) == [.getTask])

            let text = "  Leave this wording.\nKeep the next line.  "
            model.commentText = text
            owner.script { $0.addComment = { _, _, _ in throw URLError(.timedOut) } }
            #expect(model.canAddComment)
            await model.addComment()
            #expect(model.commentText == text)

            let storedText = "Leave this wording.\nKeep the next line."
            let comment = TaskComment(
                id: UUID(), taskID: taskID, authorKind: .owner, authorSeatID: nil,
                text: storedText, createdAt: time(10))
            let updated = page(state, comments: [comment])
            owner.script {
                $0.addComment = { _, _, key in
                    .completed(AddCommentResult(commentID: comment.id), key: key.value, command: .addComment)
                }
                $0.task = { _ in updated }
            }
            await model.addComment()
            let writes = owner.calls.filter { $0.operation == .addTaskComment }
            try #require(writes.count == 2)
            #expect(writes.allSatisfy { $0.body == .object(["text": .string(text)]) })
            #expect(writes.allSatisfy { $0.path == ["id": taskID.contractString] })
            #expect(writes[0].key != nil)
            #expect(writes[0].key == writes[1].key)
            #expect(model.commentText.isEmpty)
            #expect(model.thread.map(\.text) == [storedText])
        }
    }

    @Test("Only questions passed on to the owner can be answered inline using the existing answer command")
    func answerInline() async throws {
        let waiting = Question(
            id: UUID(), taskID: taskID, askingSeatID: agentID, text: "Which folder?", assumption: "",
            blocking: true, outcome: .passedOn, askedAt: time(1))
        let other = Question(
            id: UUID(), taskID: taskID, askingSeatID: agentID, text: "Which file?", assumption: "",
            blocking: true, outcome: .passedOn, askedAt: time(2))
        let hold = TaskScreenFixtures.hold(.ownerQuestion, taskID: taskID)
        let inbox = [ownerRequest(for: waiting, holdID: hold.id), ownerRequest(for: other, state: .resolved)]
        let (model, owner) = await loaded(page(questions: [waiting, other], inboxItems: inbox, holds: [hold]))
        #expect(model.isWaitingForAnswer(waiting.id))
        #expect(!model.isWaitingForAnswer(other.id))
        model.answerTexts[waiting.id] = " \n"
        #expect(!model.canAnswer(waiting.id))
        await model.answer(waiting.id)
        model.answerTexts[other.id] = "A file"
        await model.answer(other.id)
        #expect(owner.calls.map(\.operation) == [.getTask])

        model.answerTexts[waiting.id] = "  The preview folder  "
        #expect(model.canAnswer(waiting.id))
        owner.script { $0.answerQuestion = { _, _, _ in throw URLError(.timedOut) } }
        await model.answer(waiting.id)
        #expect(model.answerTexts[waiting.id] == "  The preview folder  ")

        let answered = Question(
            id: waiting.id, taskID: taskID, askingSeatID: agentID, text: waiting.text, assumption: "",
            blocking: true, outcome: .answered, answer: "The preview folder",
            basis: .owner, answeredByKind: .owner, askedAt: waiting.askedAt, answeredAt: time(3))
        let updated = page(questions: [answered, other])
        owner.script {
            $0.answerQuestion = { _, _, key in TaskScreenFixtures.plain(.answerQuestion, key: key) }
            $0.task = { _ in updated }
        }
        await model.answer(waiting.id)
        let writes = owner.calls.filter { $0.operation == .answerQuestion }
        try #require(writes.count == 2)
        #expect(writes.allSatisfy { $0.path == ["id": waiting.id.contractString] })
        #expect(writes.allSatisfy { $0.body == .object(["answer": .string("The preview folder")]) })
        #expect(writes[0].key != nil)
        #expect(writes[0].key == writes[1].key)
        #expect(model.answerTexts[waiting.id] == nil)
        #expect(!model.isWaitingForAnswer(waiting.id))
        #expect(model.thread.last?.id == .answer(waiting.id))
    }

    @Test("A nonblocking question still waiting for the owner can be answered on a Done task")
    func answerOnDone() async {
        let question = Question(
            id: UUID(), taskID: taskID, askingSeatID: agentID, text: "Which folder?", assumption: "",
            blocking: false, outcome: .passedOn, askedAt: time(1))
        let (model, owner) = await loaded(page(.done, questions: [question], inboxItems: [ownerRequest(for: question)]))
        owner.script { $0.answerQuestion = { _, _, key in TaskScreenFixtures.plain(.answerQuestion, key: key) } }
        model.answerTexts[question.id] = "The preview folder"

        #expect(model.canAnswer(question.id))
        await model.answer(question.id)
        #expect(owner.calls.map(\.operation) == [.getTask, .answerQuestion, .getTask])
    }

    @Test("Comments respect the request's length limit without truncating what the owner wrote")
    func commentLength() async {
        let (model, owner) = await loaded(page())
        let limit = AddCommentRequest.textLimit
        model.commentText = String(repeating: "a", count: limit - 2) + "e\u{301}"
        #expect(model.canAddComment)
        model.commentText += "e\u{301}"
        #expect(model.isCommentTooLong)
        #expect(!model.canAddComment)
        await model.addComment()
        #expect(model.commentText.unicodeScalars.count == limit + 2)
        #expect(owner.calls.map(\.operation) == [.getTask])
    }

    @Test("Activity names who added a comment, and a deleted task has no thread or composer")
    func deletedTask() async {
        let workspaceID = UUID()
        let comment = TaskComment(
            id: UUID(), taskID: taskID, authorKind: .seat, authorSeatID: agentID,
            text: "Adjust the example.", createdAt: time(1))
        let added = EventRecord(
            id: UUID(), workspaceID: workspaceID, seq: 1, at: time(1), type: .commentAdded,
            actorKind: .seat, actorID: agentID, taskID: taskID)
        let deleted = EventRecord(
            id: UUID(), workspaceID: workspaceID, seq: 2, at: time(2), type: .contentDeleted,
            actorKind: .owner, taskID: taskID)
        let (model, owner) = await loaded(page(.done, comments: [comment], events: [added, deleted]))
        #expect(model.thread.isEmpty)
        #expect(!model.showsCommentComposer)
        model.commentText = "A new comment"
        await model.addComment()
        #expect(owner.calls.map(\.operation) == [.getTask])
        #expect(model.log.first?.text == "Example agent added a comment.")
        #expect(model.log.count == 2)
    }
}
