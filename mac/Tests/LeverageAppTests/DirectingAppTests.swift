import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

@MainActor
@Suite("Directing agents in the app")
struct DirectingAppTests {
    @Test("FR-125 and FR-127 preserve the server's oldest-first order across cursor pages")
    func chatOrder() async {
        let owner = FakeOwnerAPI()
        let oldest = message("First"), older = message("Second")
        let boundary = message("Third"), newest = message("Fourth")
        owner.script {
            $0.ownerChat = { before in
                if before == boundary.id { return OwnerChatPage(messages: [oldest, older]) }
                return OwnerChatPage(messages: [boundary, newest], before: boundary.id)
            }
        }
        let model = ChatModel(api: owner)
        await model.load()
        #expect(model.messages.map(\.id) == [boundary.id, newest.id])
        #expect(model.before == boundary.id)
        await model.loadEarlier()
        #expect(model.messages.map(\.id) == [oldest.id, older.id, boundary.id, newest.id])
        #expect(model.before == nil)
        #expect(owner.calls.last(where: { $0.operation == .getOwnerChat })?.query["before"] == boundary.id.contractString)
        #expect(ChatCopy.notice.text == "Every connected agent can read this chat.")
    }

    @Test("FR-131 a mention says that an app-run reply is best-effort and may run with its tools on")
    func bestEffortReplyCopy() {
        #expect(ChatCopy.bestEffortReplies.text == "An agent the app runs replies with best-effort isolation. "
            + "One whose tool has no read-only mode, such as Antigravity, replies with its tools on.")
        #expect(MentionComposer.showsBestEffortNote(for: MentionDraft()) == false)
        var draft = MentionDraft()
        draft.pickAgent(id: UUID(), name: "Gemini")
        #expect(MentionComposer.showsBestEffortNote(for: draft))
    }

    @Test("FR-154 reveals a linked older message once its page arrives while the newest message stays the same")
    func revealsRetainedChatSource() async {
        let owner = FakeOwnerAPI()
        let older = message("Older source"), newest = message("Latest")
        owner.script {
            $0.ownerChat = { before in
                if before == newest.id { return OwnerChatPage(messages: [older]) }
                return OwnerChatPage(messages: [newest], before: newest.id)
            }
        }
        let model = ChatModel(api: owner)
        await model.load()
        #expect(model.loadedSource(older.id) == nil)
        await model.load(revealing: older.id)
        #expect(model.messages.last?.id == newest.id)
        #expect(model.loadedSource(older.id) == older.id)
    }

    @Test("FR-126, FR-133 and FR-135 send text, seat, task, delegation and No project in one post")
    func send() async throws {
        let owner = FakeOwnerAPI()
        let taskID = UUID(), seatID = UUID()
        owner.script {
            $0.postChatMessage = { _, _ in throw URLError(.timedOut) }
            $0.ownerChat = { _ in OwnerChatPage(messages: []) }
        }
        let model = ChatModel(api: owner)
        model.draft.text = "  Please make a follow-up.   "
        model.draft.pickTask(id: taskID, title: "Finish update")
        model.draft.pickAgent(id: seatID, name: "Claude")
        model.draft.requestsTask = true
        model.draft.delegate = true
        await model.send()
        #expect(owner.calls.isEmpty)
        model.draft.project = .noProject
        await model.send()
        owner.script {
            $0.postChatMessage = { _, key in
                .completed(ChatPosted(messageID: UUID(), mentionIDs: [UUID()]), key: key.value, command: .postChatMessage)
            }
        }
        await model.send()
        let posts = owner.calls.filter { $0.operation == .postChatMessage }
        try #require(posts.count == 2)
        #expect(posts[0].key == posts[1].key)
        #expect(posts[0].body == .object([
            "text": .string("Please make a follow-up."),
            "task_id": .string(taskID.contractString),
            "mentioned_seat_ids": .array([.string(seatID.contractString)]),
            "delegate": .bool(true),
            "new_task_request": .object(["project_id": .null])
        ]))
        #expect(model.draft == MentionDraft())
    }

    @Test("FR-126 preserves an ambiguous send and its key when the owner leaves Chat and returns")
    func retriesAcrossNavigation() async throws {
        let rig = ShellRig()
        let context = ScreenContext(owner: rig.owner, feed: EventFeed(owner: rig.owner),
                                    health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        rig.owner.script {
            $0.postChatMessage = { _, _ in throw URLError(.timedOut) }
            $0.ownerChat = { _ in OwnerChatPage(messages: []) }
        }
        context.navigator.show(.chat)
        let chat = context.chat
        chat.draft.text = "Please check this."
        chat.draft.pickAgent(id: UUID(), name: "Claude")
        await chat.send()

        context.navigator.show(.needsYou)
        context.navigator.show(.chat)
        #expect(context.chat === chat)
        #expect(context.chat.draft.text == "Please check this.")
        rig.owner.script {
            $0.postChatMessage = { _, key in
                .completed(ChatPosted(messageID: UUID(), mentionIDs: [UUID()]), key: key.value, command: .postChatMessage)
            }
        }
        await context.chat.send()
        let writes = rig.owner.calls.filter { $0.operation == .postChatMessage }
        try #require(writes.count == 2)
        #expect(writes[0].key == writes[1].key)
        #expect(writes[0].body == writes[1].body)
    }

    enum RearmSurface: Sendable { case chat, task }

    @Test("FR-128 binds Ask again to one ended attempt across lost responses and stale repeat clicks",
          arguments: [RearmSurface.chat, .task])
    func rearmRetries(surface: RearmSurface) async throws {
        let owner = FakeOwnerAPI()
        let task = TaskSummary(id: UUID(), title: "Invite email", state: .working)
        let item = message("Draft")
        let mentionID = UUID(), seatID = UUID(), first = UUID(), second = UUID()
        let opened = Date(timeIntervalSince1970: 1)
        func ended(_ attempt: UUID) -> OwnerMentionStatus {
            OwnerMentionStatus(id: mentionID, seatID: seatID, state: .waiting, openedAt: opened,
                               ending: .interrupted, agentState: .idle, canReply: true, canAskAgain: true,
                               latestAttemptID: attempt)
        }
        let firstStatus = ended(first), secondStatus = ended(second)
        let projection = Locked(firstStatus)
        let receipt = Locked(RearmReceipt(waiting: first))
        owner.script {
            $0.ownerChat = { _ in OwnerChatPage(messages: [OwnerChatMessage(message: item.message, mentions: [projection.value])]) }
            $0.task = { _ in TaskPage(task: task, reviewerSeatExists: true, asOfSeq: 1, mentions: [projection.value]) }
            $0.askMentionAgain = { _, key in
                let outcome = receipt.update { $0.arm(key.value) }
                if outcome == .lost { throw URLError(.timedOut) }
                if outcome == .unavailable {
                    return .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value, command: .askMentionAgain)
                }
                return TaskScreenFixtures.plain(.askMentionAgain, key: key)
            }
        }
        let chat = ChatModel(api: owner)
        let page = TaskPageModel(taskID: task.id, api: owner, noteRead: { _ in })
        await chat.load()
        await page.load()
        func ask(_ status: OwnerMentionStatus) async {
            switch surface {
            case .chat: await chat.askAgain(status)
            case .task: await page.updateMention(status, rearm: true)
            }
        }

        await ask(firstStatus) // Committed, but the response was lost.
        await ask(firstStatus) // Returns the receipt.
        #expect(receipt.value.armed == [first])

        receipt.update { $0.waiting = second }
        await ask(firstStatus) // The visible row still names the earlier attempt.
        #expect(receipt.value.armed == [first])
        projection.value = secondStatus
        await chat.load()
        await page.load()
        #expect(MentionDisplay(status: firstStatus, now: opened, name: "Claude").line ==
                MentionDisplay(status: secondStatus, now: opened, name: "Claude").line)

        await ask(secondStatus)
        await ask(secondStatus)
        #expect(receipt.value.armed == [first, second])
        let keys = owner.calls.filter { $0.operation == .askMentionAgain }.compactMap(\.key)
        try #require(keys.count == 5)
        #expect(keys[0] == keys[1] && keys[0] == keys[2])
        #expect(keys[3] == keys[4] && keys[0] != keys[3])
    }

    private struct RearmReceipt {
        enum Outcome { case lost, completed, unavailable }
        var waiting: UUID?
        var keys: Set<String> = []
        var armed: [UUID] = []

        mutating func arm(_ key: String) -> Outcome {
            if keys.contains(key) { return .completed }
            guard let waiting else { return .unavailable }
            keys.insert(key)
            armed.append(waiting)
            self.waiting = nil
            return armed.count == 1 ? .lost : .completed
        }
    }

    @Test("FR-130 and FR-136 send distinct commands for Ask again, withdrawal and deletion")
    func mentionCommands() async throws {
        let owner = FakeOwnerAPI()
        let item = message("Draft")
        let mention = UUID()
        let status = OwnerMentionStatus(id: mention, seatID: UUID(), state: .waiting, openedAt: .now,
                                        canReply: true, canAskAgain: true)
        let current = Locked(item)
        owner.script {
            $0.askMentionAgain = { _, key in TaskScreenFixtures.plain(.askMentionAgain, key: key) }
            $0.withdrawMention = { _, key in TaskScreenFixtures.plain(.withdrawMention, key: key) }
            $0.deleteChatMessage = { _, key in
                current.value = OwnerChatMessage(message: ChatMessage(
                    id: item.id, authorKind: .owner, authorName: "You", text: nil, createdAt: .distantPast, deletedAt: .now))
                return TaskScreenFixtures.plain(.deleteChatMessage, key: key)
            }
            $0.ownerChat = { _ in OwnerChatPage(messages: [current.value]) }
        }
        let model = ChatModel(api: owner)
        await model.askAgain(status)
        await model.withdraw(mention)
        await model.delete(item.id)
        let commands = owner.calls.filter { $0.key != nil }
        #expect(commands.map(\.operation) == [.askMentionAgain, .withdrawMention, .deleteChatMessage])
        #expect(commands.map { $0.path["id"] } == [mention.contractString, mention.contractString, item.id.contractString])
        #expect(model.messages.first?.message.text == nil)
        #expect(model.messages.first?.message.deletedAt != nil)
    }

    @Test("FR-132 sends a task comment with the selected seat id and shows its own status")
    func comment() async throws {
        let owner = FakeOwnerAPI()
        let task = TaskSummary(id: UUID(), title: "Invite email", state: .working)
        let seatID = UUID(), mentionID = UUID()
        let comment = TaskComment(id: UUID(), taskID: task.id, authorKind: .owner, authorSeatID: nil,
                                  text: "Please check this.", createdAt: .now, mentionIDs: [mentionID])
        let mention = OwnerMentionStatus(id: mentionID, seatID: seatID, state: .waiting, openedAt: .now, canReply: true)
        let page = TaskPage(task: task, names: [LogName(kind: .seat, id: seatID, name: "Claude")],
                            reviewerSeatExists: false, asOfSeq: 1, comments: [comment], mentions: [mention])
        owner.script {
            $0.task = { _ in page }
            $0.addComment = { _, _, key in
                .completed(AddCommentResult(commentID: comment.id, mentionIDs: [mentionID]), key: key.value, command: .addComment)
            }
        }
        let model = TaskPageModel(taskID: task.id, api: owner, noteRead: { _ in })
        await model.load()
        model.commentDraft.text = "Please check this. @Claude"
        model.commentDraft.pickAgent(id: seatID, name: "Claude")
        await model.addComment()
        let call = try #require(owner.calls.first { $0.operation == .addTaskComment })
        #expect(call.body?["mentioned_seat_ids"] == .array([.string(seatID.contractString)]))
        #expect(call.path["id"] == task.id.contractString)
        #expect(model.mentions(for: try #require(model.thread.first)) == [mention])
        #expect(model.mentionedName(seatID) == "Claude")
    }

    @Test("FR-154 replies to the selected task entry and dismisses the chat entry from the same group")
    func group() async throws {
        let owner = FakeOwnerAPI()
        let first = OwnerMentionEntry(mentionID: UUID(), source: .chat, sourceID: UUID(), text: "Check chat", openedAt: .now)
        let second = OwnerMentionEntry(mentionID: UUID(), source: .task, sourceID: UUID(), taskID: UUID(),
                                       text: "Check the task", openedAt: .now)
        let groupID = UUID(), seat = UUID()
        let open = Locked(Self.group(id: groupID, seatID: seat, entries: [first, second], revision: 2))
        owner.script {
            $0.listInbox = { _, _ in InboxPage(items: [open.value], nextAfterSeq: 1) }
            $0.submitSolution = { command, key in
                if command.operation == .replyToAgentMention {
                    open.value = Self.group(id: groupID, seatID: seat, entries: [first], revision: 3)
                    return TaskScreenFixtures.plain(.replyToAgentMention, key: key)
                }
                return TaskScreenFixtures.plain(.dismissAgentMention, key: key)
            }
        }
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in })
        await model.load()
        let row = try #require(model.rows.first)
        await model.pick(number: 3, on: row)
        #expect(model.solutionEditor?.mention == second)
        model.solutionText = "  Done. "
        await model.confirmSolution()
        let remaining = try #require(model.rows.first)
        #expect(remaining.item?.mentions == [first])
        await model.pick(number: 2, on: remaining)
        let writes = owner.calls.filter { $0.operation == .replyToAgentMention || $0.operation == .dismissAgentMention }
        try #require(writes.count == 2)
        #expect(writes[0].path["id"] == second.mentionID.contractString)
        #expect(writes[0].body?["text"] == .string("Done."))
        #expect(writes[0].body?["binding"]?["revision"] == .number(2))
        #expect(writes[0].body?["binding"]?["shown_values"]?["mention_id"] == .string(second.id.contractString))
        #expect(writes[1].path["id"] == first.mentionID.contractString)
        #expect(writes[1].body?["binding"]?["revision"] == .number(3))
        #expect(remaining.solutions.last?.choice == .other)
    }

    @Test("FR-133 task page, Board and command menu use the owner's allowed delegation choices")
    func delegation() async throws {
        let rig = ShellRig()
        let seat = NamedSeat(id: UUID(), name: "Claude")
        let task = TaskSummary(id: UUID(), title: "Prepare update", state: .ready)
        let delegation = TaskDelegation(seat: seat, waiting: true, canClear: true, choices: [seat])
        let boardTask = BoardTask(task: task, delegation: delegation)
        let page = TaskPage(task: task, reviewerSeatExists: false, asOfSeq: 1, delegation: delegation)
        rig.owner.script {
            $0.task = { _ in page }
            $0.board = { Board(tasks: [boardTask], asOfSeq: 1, reviewerSeatExists: false) }
            $0.setDelegate = { _, _, key in TaskScreenFixtures.plain(.setDelegate, key: key) }
            $0.clearDelegate = { _, key in TaskScreenFixtures.plain(.clearDelegate, key: key) }
        }
        let context = ScreenContext(owner: rig.owner, feed: EventFeed(owner: rig.owner),
                                    health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        await context.board.load()
        #expect(context.board.cards.first?.delegateLine == "Waiting for Claude")
        context.navigator.selectedBoardTaskID = task.id
        let menu = CommandMenuModel(context: context)
        await menu.readTask()
        let new = try #require(menu.entries.first { $0.destination == .delegateTo(seat.id) })
        let clear = try #require(menu.entries.first { $0.destination == .taskAction(.clearDelegate) })
        await menu.perform(new)
        let model = context.taskPageModel(for: task.id)
        await model.perform(.delegate)
        #expect(model.showsDelegatePicker)
        #expect(model.delegateChoices == [seat])
        await model.changeDelegate(to: UUID())
        await menu.perform(clear)
        _ = await context.clearDelegateFromBoard(taskID: task.id)
        let writes = rig.owner.calls.filter { $0.operation == .setDelegate || $0.operation == .clearDelegate }
        #expect(writes.map(\.operation) == [.setDelegate, .clearDelegate, .clearDelegate])
        #expect(writes.first?.body?["delegate_seat_id"] == .string(seat.id.contractString))
    }

    private func message(_ text: String) -> OwnerChatMessage {
        OwnerChatMessage(message: ChatMessage(
            id: UUID(), authorKind: .owner, authorName: "You", text: text, createdAt: Date(timeIntervalSince1970: 1)))
    }

    private nonisolated static func group(id: UUID, seatID: UUID, entries: [OwnerMentionEntry], revision: Int) -> InboxItem {
        var item = InboxItem(id: id, kind: .agentMentionedYou, aboutKind: .seat, aboutID: seatID,
                             choices: [.reply, .dismiss, .other], openedAt: .now, openedSeq: 1, mentions: entries)
        item.revision = revision
        item.solutions = entries.flatMap { entry in
            let shown: [String: JSONValue] = ["mention_id": .string(entry.id.contractString)]
            return [InboxSolution(choice: .reply, text: "Reply", shownValues: shown),
                    InboxSolution(choice: .dismiss, text: "Dismiss", shownValues: shown)]
        } + [InboxSolution(choice: .other, text: "Other")]
        return item
    }
}
