import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

/// The interface fields of agent outward actions (FR-210 to FR-212): every one
/// is optional, and absent means today's behavior.
@Suite("Agent outward actions models")
struct AgentOutwardActionsModelsTests {
    private func encoded<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try LeverageJSON.encoder().encode(value)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try LeverageJSON.decoder().decode(type, from: Data(json.utf8))
    }

    private let id = "11111111-1111-4111-8111-111111111111"

    @Test("an action input with no id and no condition sends neither key")
    func actionInputOmitsNil() throws {
        let object = try encoded(ActionInput(kind: .publish, description: "Publish the page"))
        #expect(Set(object.keys) == ["kind", "description"])
    }

    @Test("an action input sends its id and condition when it has them")
    func actionInputSendsBoth() throws {
        let uuid = try #require(UUID(uuidString: id))
        let object = try encoded(
            ActionInput(kind: .send, description: "Email it", id: uuid, condition: "CI is green on the pull request"))
        #expect(object["id"] as? String == id)
        #expect(object["condition"] as? String == "CI is green on the pull request")
        #expect(object["kind"] as? String == "send")
    }

    @Test("an action input decodes with and without the new keys")
    func actionInputDecodes() throws {
        let plain = try decode(ActionInput.self, #"{"kind":"publish","description":"d"}"#)
        #expect(plain.id == nil && plain.condition == nil)
        let full = try decode(ActionInput.self, #"{"id":"\#(id)","kind":"send","description":"d","condition":"c"}"#)
        #expect(full.id == UUID(uuidString: id) && full.condition == "c")
    }

    private let actionBase =
        #""id":"\#(UUID().uuidString)","task_id":"\#(UUID().uuidString)","kind":"publish","description":"d","state":"contracted","position":1"#

    @Test("an action reads without the new keys")
    func actionWithoutNewKeys() throws {
        let action = try decode(Action.self, "{\(actionBase)}")
        #expect(action.condition == nil && action.addedBySeatID == nil && action.startEvidence == nil)
    }

    @Test("an action reads its condition, adding seat and start evidence")
    func actionWithNewKeys() throws {
        let link = try decode(
            Action.self,
            #"{\#(actionBase),"condition":"CI is green","added_by_seat_id":"\#(id)","start_evidence":{"kind":"link","value":"https://example.com/c/1"}}"#)
        #expect(link.condition == "CI is green")
        #expect(link.addedBySeatID == UUID(uuidString: id))
        #expect(link.startEvidence == Action.StartEvidence(kind: .link, value: "https://example.com/c/1"))
        let note = try decode(Action.self, #"{\#(actionBase),"start_evidence":{"kind":"note","value":"checked"}}"#)
        #expect(note.startEvidence?.kind == .note)
    }

    private let seatJSON =
        #""id":"\#(UUID().uuidString)","name":"A","provider":"claude","role":"builder","enabled":true,"paused":false,"permissions":{"work":true,"deliver":true,"create":true},"wanted_running":false"#

    @Test("a seat reads may_add_actions only when present")
    func seatMayAddActions() throws {
        #expect(try decode(Seat.self, "{\(seatJSON)}").mayAddActions == nil)
        #expect(try decode(Seat.self, #"{\#(seatJSON),"may_add_actions":true}"#).mayAddActions == true)
        #expect(try decode(Seat.self, #"{\#(seatJSON),"may_add_actions":false}"#).mayAddActions == false)
    }

    @Test("a seat list reads agent_actions_enabled only when present")
    func seatsListFlag() throws {
        #expect(try decode(SeatsList.self, #"{"seats":[],"as_of_seq":3}"#).agentActionsEnabled == nil)
        #expect(try decode(SeatsList.self, #"{"seats":[],"as_of_seq":3,"agent_actions_enabled":true}"#).agentActionsEnabled == true)
    }

    @Test("Connect and Change send may_add_actions only when set")
    func seatRequests() throws {
        #expect(try encoded(ConnectSeatRequest(name: "A", role: .builder)).keys.contains("may_add_actions") == false)
        #expect(
            try encoded(ConnectSeatRequest(name: "A", role: .builder, mayAddActions: true))["may_add_actions"] as? Bool == true)
        #expect(try encoded(ChangeSeatRequest()).isEmpty)
        #expect(try encoded(ChangeSeatRequest(mayAddActions: false))["may_add_actions"] as? Bool == false)
    }

    @Test("a contract draft sends an existing action's id and trimmed condition, and none for a new one")
    func draftActions() throws {
        let uuid = try #require(UUID(uuidString: id))
        var draft = ContractDraft()
        draft.title = "Task"
        draft.actions = [
            OutwardActionDraft(kind: .publish, description: "Existing", actionID: uuid, condition: "  CI is green  "),
            OutwardActionDraft(kind: .send, description: "New", condition: "   "),
            OutwardActionDraft(kind: .send, description: "Long", condition: String(repeating: "x", count: 600)),
        ]
        let sent = draft.completeRequest().actions
        #expect(sent[0] == ActionInput(kind: .publish, description: "Existing", id: uuid, condition: "CI is green"))
        #expect(sent[1] == ActionInput(kind: .send, description: "New"))
        #expect(sent[2].condition?.count == 500)
    }
}

@Suite("Agent outward actions over HTTP")
struct AgentOutwardActionsClientTests {
    private let key = IdempotencyKey("made-up-agent-actions-key")!

    @Test("An agent can add Publish and Send, with an advisory condition on Publish")
    func createTaskWithActions() async throws {
        let host = "create-task.agent-actions.test"
        let session = StubURLProtocol.session(host: host, answer: .init(status: 200, body: Data("""
            {"key":"\(key.value)","command":"add_task","outcome":"completed",
             "result":{"task_id":"00000000-0000-4000-8000-000000000301","state":"ready"},"refusal":null}
            """.utf8)))
        defer { session.invalidateAndCancel() }
        let api: any AgentAPI = AgentClient(baseURL: URL(string: "http://\(host)")!, seatToken: "made-up", session: session)
        let request = CreateTaskRequest(title: "Release", criteria: [CriterionInput(text: "Check the page", kind: .review)], actions: [
            ActionInput(kind: .publish, description: "Merge the change", condition: "CI passed"),
            ActionInput(kind: .send, description: "Tell the team")
        ])

        _ = try await api.createTask(request, key: key)
        let sent = try #require(StubURLProtocol.requests(host: host).first)
        #expect(sent.url?.path == "/v1/tasks")
        let body = try LeverageJSON.decoder().decode([String: JSONValue].self, from: #require(sent.body))
        #expect(body["actions"] == .array([
            .object(["kind": .string("publish"), "description": .string("Merge the change"), "condition": .string("CI passed")]),
            .object(["kind": .string("send"), "description": .string("Tell the team")])
        ]))
    }

    @Test("A conditional start sends only the builder's evidence", arguments: [
        OutwardAction.StartEvidence(kind: .link, value: "https://example.com/checks/1"),
        OutwardAction.StartEvidence(kind: .note, value: "All checks passed")
    ])
    func startActionWithEvidence(_ evidence: OutwardAction.StartEvidence) async throws {
        let host = "\(evidence.kind.rawValue).agent-actions.test"
        let session = StubURLProtocol.session(host: host, answer: .init(status: 200, body: Data("""
            {"key":"\(key.value)","command":"start_action","outcome":"completed","result":null,"refusal":null}
            """.utf8)))
        defer { session.invalidateAndCancel() }
        let api: any AgentAPI = AgentClient(baseURL: URL(string: "http://\(host)")!, seatToken: "made-up", session: session)
        let task = UUID(), action = UUID()

        _ = try await api.startAction(taskID: task, actionID: action, evidence: evidence, key: key)
        let sent = try #require(StubURLProtocol.requests(host: host).first)
        #expect(sent.method == "POST")
        #expect(sent.url?.path == "/v1/tasks/\(task.contractString)/actions/\(action.contractString)/start")
        #expect(sent.header("Idempotency-Key") == key.value)
        #expect(sent.header("Content-Type") == "application/json")
        let body = try LeverageJSON.decoder().decode([String: JSONValue].self, from: #require(sent.body))
        #expect(body == ["evidence": .object(["kind": .string(evidence.kind.rawValue), "value": .string(evidence.value)])])
    }
}
