import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@Suite("Mention client calls")
struct MentionClientTests {
    private let id = UUID(uuidString: "00000000-0000-4000-8000-0000000000A1")!
    private let key = IdempotencyKey("made-up-mention-key")!

    @Test("Agent and owner chat use separate bearer-scoped paths and a lowercase cursor")
    func chatPagination() async throws {
        let host = "mention-page.test"
        let answer = StubURLProtocol.Answer(status: 200, json: #"{"messages":[],"before":null}"#)
        let session = StubURLProtocol.session(host: host, answers: [answer, answer])
        let url = try #require(URL(string: "http://\(host):3000"))
        let agent = AgentClient(baseURL: url, seatToken: "made-up-seat", session: session)
        let owner = OwnerClient(baseURL: url, sessionToken: "made-up-owner", session: session)

        #expect(try await agent.chat(before: id).messages.isEmpty)
        #expect(try await owner.ownerChat(before: id).messages.isEmpty)
        let requests = StubURLProtocol.requests(host: host)
        #expect(requests.map { $0.url?.path } == ["/v1/chat", "/v1/owner/chat"])
        #expect(requests.map { $0.header("Authorization") } == ["Bearer made-up-seat", "Bearer made-up-owner"])
        #expect(requests.allSatisfy { $0.url?.query == "before=\(id.contractString)" })
    }

    @Test("A projectless request encodes project_id as null and binds delegation to the seat id")
    func ownerChatBody() throws {
        let data = try LeverageJSON.encoder().encode(PostChatMessageRequest(
            text: "Example", taskID: id, mentionedSeatIDs: [id], delegate: true,
            newTaskRequest: NewTaskRequest(projectID: nil)))
        let json = try LeverageJSON.decoder().decode(JSONValue.self, from: data)
        #expect(json["new_task_request"]?["project_id"] == .null)
        #expect(json["mentioned_seat_ids"] == .array([.string(id.contractString)]))
        #expect(json["delegate"] == .bool(true))
    }

    @Test("The helper sends only a mention attempt subject and its idempotency key over HTTP")
    func helperReport() async throws {
        let host = "mention-interruption.test"
        let url = try #require(URL(string: "http://\(host):3000"))
        let client = HelperClient(transport: HTTPTransport(baseURL: url, token: "made-up-helper", session:
            StubURLProtocol.session(host: host, answer: .init(status: 200, json: """
                {"key":"\(key.value)","command":"report_mention_limit","outcome":"completed","result":null,"refusal":null}
                """))))
        let report = LimitReport(credentialID: id, seatID: UUID(), work: .mentionAttempt(id), window: .weekly,
                                 resetAt: nil, observedAt: Date(), toolVersion: "Example")
        let result = try await client.reportLimit(credentialID: id, report, key: key)
        #expect(result.command == .reportMentionLimit)
        let request = try #require(StubURLProtocol.requests(host: host).first)
        #expect(request.url?.path == ContractOperation.reportLimit.path.replacingOccurrences(of: "{id}", with: id.contractString))
        #expect(request.header("Idempotency-Key") == key.value)
        #expect(request.header("Authorization") == "Bearer made-up-helper")
        let body = try LeverageJSON.decoder().decode(JSONValue.self, from: #require(request.body))
        #expect(body["mention_attempt_id"] == .string(id.contractString))
        for field in ["task_id", "review_id", "job_id"] { #expect(body[field] == nil) }
    }

    @Test("An agent reply decodes a disabled target alongside an admitted mention")
    func partialMentionOutcome() async throws {
        let host = "mention-partial.test"
        let url = try #require(URL(string: "http://\(host):3000"))
        let session = StubURLProtocol.session(host: host, answer: .init(status: 200, json: """
            {"key":"\(key.value)","command":"reply_to_mention","outcome":"completed","refusal":null,
             "result":{"reply_id":"\(id.contractString)","outcomes":[
              {"target":{"seat_id":"\(id.contractString)"},"outcome":"invalid_state","mention_id":null},
              {"target":{"alias":"owner"},"outcome":"admitted","mention_id":"\(id.contractString)"}
             ]}}
            """))
        let client = AgentClient(baseURL: url, seatToken: "made-up-seat", session: session)
        let reply = try await client.replyToMention(
            mentionID: id, MentionReplyRequest(attemptID: id, text: "Example", mentions: [.seat(id), .alias(.owner)]), key: key)
        let result = try #require(try reply.completedResult())
        #expect(result.outcomes.map(\.outcome.rawValue) == ["invalid_state", "admitted"])
        #expect(result.outcomes.map(\.mentionID) == [nil, id])
    }

    @Test("Agent reply, cost and task creation have attempt or mention identifiers in their own requests")
    func agentBodies() throws {
        let encoder = LeverageJSON.encoder()
        let decoder = LeverageJSON.decoder()
        let reply = try decoder.decode(JSONValue.self, from: encoder.encode(MentionReplyRequest(
            attemptID: id, text: "Example", mentions: [.alias(.owner), .seat(id)], newTaskID: id)))
        #expect(reply["attempt_id"] == .string(id.contractString))
        #expect(reply["new_task_id"] == .string(id.contractString))
        #expect(reply["mentions"]?.arrayValue == [.object(["alias": .string("owner")]),
                                                 .object(["seat_id": .string(id.contractString)])])
        let cost = try decoder.decode(JSONValue.self, from: encoder.encode(MentionCostRequest(
            attemptID: id, tokens: 9, spend: 1.25)))
        #expect(cost["attempt_id"] == .string(id.contractString))
        #expect(cost["tokens"] == .number(9))
        #expect(cost["spend"] == .number(1.25))
        let failure = try decoder.decode(JSONValue.self, from: encoder.encode(MentionFailRequest(attemptID: id)))
        #expect(failure == .object(["attempt_id": .string(id.contractString)]))
        let task = try decoder.decode(JSONValue.self, from: encoder.encode(CreateTaskRequest(
            title: "Example", criteria: [], mentionID: id)))
        #expect(task["mention_id"] == .string(id.contractString))
        #expect(task["project_id"] == nil)
        #expect(task["attempt_id"] == nil, "an older client's request names no attempt")
        let attempt = UUID()
        let proposal = try decoder.decode(JSONValue.self, from: encoder.encode(CreateTaskRequest(
            title: "Example", criteria: [], mentionID: id, attemptID: attempt)))
        #expect(proposal["attempt_id"] == .string(attempt.contractString))
    }
}
