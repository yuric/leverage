import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

extension LeverageEndToEnd {
    @Suite(.timeLimit(.minutes(Patience.minutes(4))))
    struct DirectingChatMCPTests {
        @Test("Two MCP seats declare the capability and reply to the same owner chat message")
        func standInChatMCP() async throws {
            let world = try await DirectingChatWorld(connection: .mcp)
            var sessions: [MCPSession] = []
            defer { sessions.forEach { $0.cleanUp() } }
            for seat in world.seats {
                let session = try MCPSession(token: seat.token, role: seat.role)
                sessions.append(session)
                _ = try session.client.initialize()
                let join = try session.call("get_join")
                #expect((join.body["text"] as? String)?.contains("Use only the material for this attempt.") == true)
            }

            let posted = try await world.post()
            var attempts: [UUID] = []
            for (seat, session) in zip(world.seats, sessions) {
                let mention = try world.mention(for: seat.id, in: posted).contractString
                let next = try session.call("get_next", ["wait": 0])
                #expect(next.body["kind"] as? String == "mention" && next.body["id"] as? String == mention)

                let chat = try session.call("get_chat")
                let messages = try #require(chat.body["messages"] as? [[String: Any]])
                let opening = try #require(messages.first { $0["id"] as? String == posted.id.contractString })
                #expect(opening["text"] as? String == world.opening)
                let attached = try #require(opening["attached_task"] as? [String: String])
                #expect(attached == ["title": world.taskTitle, "state": "ideas"])
                #expect(opening["mentions"] == nil)

                let start = try session.call("start_mention", ["id": mention])
                let attempt = try #require((start.body["result"] as? [String: Any])?["attempt_id"] as? String)
                attempts.append(try #require(UUID(uuidString: attempt)))
                let material = try session.call("get_mention", ["id": mention, "attempt": attempt])
                #expect(material.body["attempt_id"] as? String == attempt)
                #expect((material.body["opening_message"] as? [String: Any])?["id"] as? String == posted.id.contractString)

                let replyKey = IdempotencyKey()
                let reply: [String: Any] = ["id": mention, "attempt_id": attempt, "text": seat.reply,
                                           "idempotency_key": replyKey.value]
                let sent = try session.call("reply_to_mention", reply)
                let repeated = try session.call("reply_to_mention", reply)
                let replyID = (sent.body["result"] as? [String: Any])?["reply_id"] as? String
                #expect(replyID != nil && (repeated.body["result"] as? [String: Any])?["reply_id"] as? String == replyID)
                #expect(sent.key == replyKey.value && repeated.key == replyKey.value)
                _ = try session.call("report_mention_cost", ["id": mention, "attempt_id": attempt, "tokens": 7, "spend": 0.25])

                try session.client.closeInput()
                #expect(try session.waitForExit() == 0)
                let stderr = try session.stderr.fileHandleForReading.readToEnd() ?? Data()
                #expect(stderr.range(of: Data(seat.token.utf8)) == nil)
            }
            #expect(Set(attempts).count == 2)
            try await world.assertReplies(to: posted, attempts: attempts)
            try await world.removeSeats()
        }
    }
}
