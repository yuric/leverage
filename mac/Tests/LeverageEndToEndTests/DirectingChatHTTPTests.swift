import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

extension LeverageEndToEnd {
    @Suite(.timeLimit(.minutes(Patience.minutes(4))))
    struct DirectingChatHTTPTests {
        @Test("Two HTTP seats read and reply to the same owner chat message")
        func standInChatHTTP() async throws {
            let world = try await DirectingChatWorld(connection: .http)
            for seat in world.seats {
                let declaration = try await seat.client.declareCapabilities(.init([.mention]), key: IdempotencyKey())
                _ = try declaration.completedResult()
            }

            let posted = try await world.post()
            var attempts: [UUID] = []
            for seat in world.seats {
                let mention = try world.mention(for: seat.id, in: posted)
                let next = try await seat.client.next(wait: 0)
                #expect(next.kind == .mention && next.id == mention.contractString)
                let chat = try await seat.client.chat(before: nil)
                let opening = try #require(chat.messages.first { $0.id == posted.id })
                #expect(opening.text == world.opening && opening.authorKind == .owner)
                #expect(opening.attachedTask == ChatTask(title: world.taskTitle, state: .ideas))
                #expect(try await seat.client.chat(before: posted.id).messages.contains { $0.text == world.earlier })

                let start = try await seat.client.startMention(mentionID: mention, key: IdempotencyKey())
                attempts.append(try #require(try start.completedResult()).attemptID)
            }
            #expect(Set(attempts).count == 2)

            for (index, seat) in world.seats.enumerated() {
                let mention = try world.mention(for: seat.id, in: posted)
                let otherSeat = world.seats[1 - index]
                let wrongSeat = try await otherSeat.client.startMention(mentionID: mention, key: IdempotencyKey())
                #expect(wrongSeat.refusal?.code == .forbidden)
                let material = try await seat.client.mention(mentionID: mention, attemptID: attempts[index])
                #expect(material.kind == .chat && material.attemptID == attempts[index])
                #expect(material.openingMessage.id == posted.id && material.openingMessage.text == world.opening)
                #expect(material.previous?.contains { $0.text == world.earlier } == true)
                #expect(material.material == nil && material.taskRequest == nil)

                let reply = MentionReplyRequest(attemptID: attempts[index], text: seat.reply)
                let replyKey = IdempotencyKey()
                let sent = try await seat.client.replyToMention(mentionID: mention, reply, key: replyKey).completedResult()
                let repeated = try await seat.client.replyToMention(mentionID: mention, reply, key: replyKey).completedResult()
                #expect(sent != nil && repeated == sent)
                let stale = try await seat.client.replyToMention(mentionID: mention, reply, key: IdempotencyKey())
                #expect(stale.refusal?.code == .invalidState)

                let costKey = IdempotencyKey()
                let cost = MentionCostRequest(attemptID: attempts[index], tokens: 7, spend: 0.25)
                for _ in 0..<2 {
                    _ = try await seat.client.reportMentionCost(mentionID: mention, cost, key: costKey).completedResult()
                }
            }
            try await world.assertReplies(to: posted, attempts: attempts)
            try await world.removeSeats()
        }
    }
}

/// Two Prompt seats are the only participants in this chat. Their replies
/// are fixed test data and their HTTP and MCP requests use the real API.
struct DirectingChatWorld {
    struct Seat: Sendable {
        let id: UUID
        let token: String
        let role: SeatRole
        let reply: String

        var client: AgentClient { AgentClient(baseURL: EndToEnd.apiURL, seatToken: token) }
    }

    let owner: OwnerClient
    let seats: [Seat]
    let opening: String
    let earlier: String
    let taskTitle: String
    private let folder: TestFolder
    private let follower: EventFollower

    init(connection: LandingPromptConnection) async throws {
        folder = try TestFolder("directing-chat-\(connection.rawValue)")
        let marker = folder.url.lastPathComponent
        owner = try await EndToEnd.owner()
        follower = try await EventFollower.fromNow(owner: owner)
        opening = "Owner asks both agents about \(marker)."
        earlier = "Earlier chat about \(marker)."
        taskTitle = "Attached idea for \(marker)"
        var connected: [Seat] = []
        for (name, role, provider) in [("Builder", SeatRole.builder, Provider.claude), ("Reviewer", .reviewer, .codex)] {
            let prompt = try await owner.connectByPrompt("\(name) \(marker)", role: role, provider: provider,
                                                         connection: connection)
            connected.append(Seat(id: prompt.seatID, token: prompt.seatToken, role: role, reply: "\(name) replies to \(marker)."))
        }
        seats = connected
        try folder.record(secrets: [EndToEnd.ownerPassword, owner.transport.token].compactMap { $0 } + seats.map(\.token))
    }

    func removeSeats() async throws {
        for seat in seats {
            _ = try await owner.removeSeat(seatID: seat.id, key: IdempotencyKey()).completedResult()
        }
    }

    func post() async throws -> OwnerChatMessage {
        let created = try await owner.addTask(AddTaskRequest(title: taskTitle, state: .ideas), key: IdempotencyKey())
        let taskID = try #require(try created.completedResult()).taskID
        _ = try await owner.postChatMessage(.init(text: earlier), key: IdempotencyKey()).completedResult()
        let outcome = try await owner.postChatMessage(
            .init(text: opening, taskID: taskID, mentionedSeatIDs: seats.map(\.id)), key: IdempotencyKey())
        let post = try #require(try outcome.completedResult())
        let chat = try await owner.ownerChat(before: nil)
        let row = try #require(chat.messages.first { $0.id == post.messageID })
        #expect(row.taskID == taskID && row.mentions.count == 2)
        #expect(Set(row.mentions.map(\.id)) == Set(post.mentionIDs))
        return row
    }

    func mention(for seat: UUID, in post: OwnerChatMessage) throws -> UUID {
        try #require(post.mentions.first { $0.seatID == seat }).id
    }

    func assertReplies(to posted: OwnerChatMessage, attempts: [UUID]) async throws {
        let chat = try await owner.ownerChat(before: nil)
        let updated = try #require(chat.messages.first { $0.id == posted.id })
        #expect(updated.mentions.map(\.state) == [.replied, .replied])
        let mentions = Set(posted.mentions.map(\.id))
        let replies = chat.messages.filter { row in row.replyToMentionID.map(mentions.contains) == true }
        #expect(replies.count == 2)
        for seat in seats {
            let reply = try #require(replies.first { $0.message.authorSeatID == seat.id })
            #expect(reply.message.text == seat.reply)
            #expect(reply.replyToMentionID == (try mention(for: seat.id, in: posted)))
        }
        let finalAttempt = try #require(attempts.last)
        _ = try await follower.wait(for: "the final mention usage report", deadline: Patience.seconds(30)) {
            $0.type == .costReported && $0.subjectID == finalAttempt
        }
        let events = await follower.seen
        for attempt in attempts {
            let costs = events.filter { $0.type == .costReported && $0.subjectID == attempt }
            let replies = events.filter { $0.type == .mentionReplied && $0.payload["attempt_id"] == .string(attempt.contractString) }
            #expect(costs.count == 1 && replies.count == 1)
            #expect(costs.first?.taskID == nil)
        }
    }
}
