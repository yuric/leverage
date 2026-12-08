import Foundation
import LeverageKit
@testable import LeverageMCP
import LeverageTestSupport
import Testing

@Suite(.serialized, .timeLimit(.minutes(Patience.minutes(1))))
struct ScriptedSessionTests {
    @Test(arguments: [
        "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05", "2099-01-01",
    ])
    func negotiatesProtocolRevision(_ revision: String) async throws {
        try await withSession { client in
            let response = try client.initialize(protocolVersion: revision)
            #expect(response["jsonrpc"] as? String == "2.0")
            let result = try #require(response["result"] as? [String: Any])
            #expect(result["protocolVersion"] as? String == (revision == "2099-01-01" ? "2025-06-18" : revision))
            let capabilities = try #require(result["capabilities"] as? [String: Any])
            #expect(Set(capabilities.keys) == ["tools"])
            let tools = try #require(capabilities["tools"] as? [String: Any])
            #expect(tools["listChanged"] as? Bool == true)
            let server = try #require(result["serverInfo"] as? [String: Any])
            #expect(server["name"] as? String == "leverage")
        }
    }

    @Test func listsAndCallsToolsAfterInitialization() async throws {
        let api = ScriptedSessionAPI()
        try await withSession(transport: api.reply) { client in
            _ = try client.initialize(protocolVersion: "2025-06-18")
            try client.send(request("tools/list", id: 20))
            let response = try #require(try client.receive() as? [String: Any])
            #expect(response["id"] as? Int == 20)
            let result = try #require(response["result"] as? [String: Any])
            let tools = try #require(result["tools"] as? [[String: Any]])
            #expect(tools.count == 41)
            let next = try #require(tools.first { $0["name"] as? String == "get_next" })
            let schema = try #require(next["inputSchema"] as? [String: Any])
            #expect(schema["type"] as? String == "object")

            let reply = try client.call(name: "get_next", arguments: ["wait": 0])
            #expect(reply["isError"] as? Bool != true)
            let content = try #require(reply["content"] as? [[String: Any]])
            #expect(content.count == 1)
            let item = try #require(content.first)
            #expect(item["type"] as? String == "text")
            let text = try #require(item["text"] as? String)
            let payload = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            #expect(payload["status"] as? Int == 200)
            #expect(payload["body"] as? [String: String] == ["kind": "none"])
        }
        let requests = await api.requests
        #expect(requests.map(\.operation) == [.declareCapabilities, .getNext])
        #expect(requests.first?.body == ["capabilities": .array([.string("mention"), .string("propose_solutions")])])
        #expect(requests.map(\.wait) == [nil, 0])
    }

    @Test("Read the board is listed and callable only after the agent's join instructions name it (FR-215)")
    func gatedToolFollowsTheAgentsJoinInstructions() async throws {
        let script = JoinScript(joins: [Self.join(gated: nil), Self.join(gated: ["get_project_board"]), Self.join(gated: nil)])
        let general = ToolCatalogTests.defaultTools.filter { $0.roles.contains(.general) }.map(\.id)
        try await withSession(transport: script.reply, role: .general) { client in
            _ = try client.initialize()
            #expect(try listedTools(client, id: 20) == general)

            // Join instructions with no gated operation change nothing and
            // send no notification: the next message is the ping's reply.
            _ = try client.call(name: "get_join")
            try client.send(request("ping", id: 21))
            #expect((try client.receive() as? [String: Any])?["id"] as? Int == 21)

            _ = try client.call(name: "get_join")
            #expect(try isToolListChanged(client.receive()))
            #expect(try listedTools(client, id: 22) == general + ["get_project_board"])
            let body = try toolBody(client.call(name: "get_project_board", arguments: [:]))
            #expect(body["tasks"] == .array([]))

            _ = try client.call(name: "get_join")
            #expect(try isToolListChanged(client.receive()))
            #expect(try listedTools(client, id: 23) == general)
            try client.send(request("tools/call", id: 24, params: ["name": "get_project_board", "arguments": [:]]))
            let refused = try #require(try client.receive() as? [String: Any])
            #expect((refused["error"] as? [String: Any])?["code"] as? Int == -32602)
        }
        #expect(await script.requests.map(\.operation)
            == [.declareCapabilities, .getJoin, .getJoin, .getProjectBoard, .getJoin])
    }

    @Test("A join that never answers holds up no tool list or ping, which make no call of their own (FR-215)")
    func toolListMakesNoCallWhileJoinHangs() async throws {
        let script = JoinScript(hangJoin: true)
        try await withSession(transport: script.reply, role: .builder) { client in
            _ = try client.initialize()
            let started = ContinuousClock.now
            #expect(try listedTools(client, id: 30) == ToolCatalogTests.defaultTools.filter { $0.roles.contains(.builder) }.map(\.id))
            try client.send(request("ping", id: 31))
            #expect((try client.receive() as? [String: Any])?["id"] as? Int == 31)
            #expect(ContinuousClock.now - started < .seconds(5))
        }
        #expect(await script.requests.isEmpty)
    }

    private func listedTools(_ client: ScriptedMCPClient, id: Int) throws -> [String] {
        try client.send(request("tools/list", id: id))
        let reply = try #require(try client.receive() as? [String: Any])
        #expect(reply["id"] as? Int == id)
        let tools = try #require((reply["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        return tools.compactMap { $0["name"] as? String }
    }

    private func isToolListChanged(_ message: Any?) -> Bool {
        let object = message as? [String: Any]
        return object?["method"] as? String == "notifications/tools/list_changed" && object?["id"] == nil
    }

    private static func join(gated: [String]?) -> JSONValue {
        var fields: [String: JSONValue] = [
            "text": .string("Fixture instructions"), "role": .string("general"), "connection": .string("mcp"),
            "permissions": .object(["work": .bool(true), "deliver": .bool(true), "create": .bool(true)]),
            "models": .null,
        ]
        if let gated { fields["gated_operations"] = .array(gated.map(JSONValue.string)) }
        return .object(fields)
    }

    @Test("Two seat sessions read the same owner chat and answer independent attempts")
    func twoSeatsAnswerOneMessage() async throws {
        let message = "00000000-0000-4000-8000-0000000000AA"
        for (role, suffix) in [(SeatRole.builder, "B1"), (.reviewer, "B2")] {
            let mention = "00000000-0000-4000-8000-0000000000" + suffix
            let attempt = "00000000-0000-4000-8000-0000000000C" + String(suffix.suffix(1))
            let replyID = "00000000-0000-4000-8000-0000000000D" + String(suffix.suffix(1))
            let requests = RecordingTransport([
                completed(),
                ToolResponse(status: 200, body: .object(["messages": .array([
                    .object(["id": .string(message.lowercased()), "text": .string("Owner message")])
                ]), "before": .null])),
                completed(.object(["attempt_id": .string(attempt.lowercased())])),
                ToolResponse(status: 200, body: .object(["opening_message": .object(["id": .string(message.lowercased())])])),
                completed(.object(["reply_id": .string(replyID.lowercased()), "outcomes": .array([])]))
            ])
            try await withSession(transport: requests.send, role: role) { client in
                _ = try client.initialize()
                let chat = try toolBody(client.call(name: "get_chat", arguments: ["before": message]))
                #expect(chat["messages"]?[0]?["id"] == .string(message.lowercased()))
                let start = try toolBody(client.call(name: "start_mention", arguments: ["id": mention]))
                #expect(start["result"]?["attempt_id"] == .string(attempt.lowercased()))
                let material = try toolBody(client.call(name: "get_mention", arguments: ["id": mention, "attempt": attempt]))
                #expect(material["opening_message"]?["id"] == .string(message.lowercased()))
                let reply = try toolBody(client.call(name: "reply_to_mention", arguments: [
                    "id": mention, "attempt_id": attempt.lowercased(), "text": "Reply " + suffix,
                    "idempotency_key": "reply-" + suffix
                ]))
                #expect(reply["result"]?["reply_id"] == .string(replyID.lowercased()))
            }
            let seen = await requests.requests
            #expect(seen.map(\.operation) == [.declareCapabilities, .getChat, .startMention, .getMention, .replyToMention])
            #expect(seen[0].body == ["capabilities": .array([.string("mention"), .string("propose_solutions")])])
            #expect(seen[1].query == [URLQueryItem(name: "before", value: message.lowercased())])
            #expect(seen[3].path == ["id": mention.lowercased()])
            #expect(seen[3].query == [URLQueryItem(name: "attempt", value: attempt.lowercased())])
            #expect(seen[4].key?.value == "reply-" + suffix)
        }
    }

    private func toolBody(_ response: [String: Any]) throws -> JSONValue {
        #expect(response["isError"] as? Bool != true)
        let content = try #require(response["content"] as? [[String: Any]])
        let text = try #require(content.first?["text"] as? String)
        let payload = try LeverageJSON.decoder().decode(JSONValue.self, from: Data(text.utf8))
        return try #require(payload["body"])
    }

    @Test func mixedBatchRepliesOnlyToRequests() async throws {
        try await withSession { client in
            _ = try client.initialize(protocolVersion: "2025-06-18")
            try client.send([
                request("ping", id: 21),
                ["jsonrpc": "2.0", "method": "notifications/unrecognized"],
                request("unknown", id: 22),
            ])
            let batch = try #require(try client.receive() as? [[String: Any]])
            #expect(batch.count == 2)
            let pong = try #require(batch.first { $0["id"] as? Int == 21 })
            let result = try #require(pong["result"] as? [String: Any])
            #expect(result.isEmpty)
            let unknown = try #require(batch.first { $0["id"] as? Int == 22 })
            let error = try #require(unknown["error"] as? [String: Any])
            #expect(error["code"] as? Int == -32601)
        }
    }

    @Test func pipelinedCallsRunSeriallyAndReplyInOrder() async throws {
        let api = ScriptedSessionAPI(firstCallDelay: Patience.scaled(.milliseconds(100)))
        try await withSession(transport: api.reply) { client in
            _ = try client.initialize(protocolVersion: "2025-06-18")
            try client.send(request("tools/call", id: 30, params: ["name": "get_next", "arguments": ["wait": 1]]))
            try client.send(request("tools/call", id: 31, params: ["name": "get_next", "arguments": ["wait": 2]]))
            let first = try #require(try client.receive() as? [String: Any])
            let second = try #require(try client.receive() as? [String: Any])
            #expect(first["id"] as? Int == 30)
            #expect(second["id"] as? Int == 31)
            #expect(first["result"] is [String: Any])
            #expect(second["result"] is [String: Any])
        }
        let requests = await api.requests
        #expect(requests.map(\.operation) == [.declareCapabilities, .getNext, .getNext])
        #expect(requests.map(\.wait) == [nil, 1, 2])
        #expect(await api.peakInFlight == 1)
    }

    @Test func malformedLineReturnsParseErrorAndKeepsSessionAlive() async throws {
        try await withSession { client in
            _ = try client.initialize(protocolVersion: "2025-06-18")
            try client.sendLine("{")
            try client.send(request("ping", id: 40))
            let malformed = try #require(try client.receive() as? [String: Any])
            #expect(malformed["jsonrpc"] as? String == "2.0")
            #expect(malformed["id"] is NSNull)
            let error = try #require(malformed["error"] as? [String: Any])
            #expect(error["code"] as? Int == -32700)
            let pong = try #require(try client.receive() as? [String: Any])
            #expect(pong["id"] as? Int == 40)
            #expect(pong["result"] is [String: Any])
        }
    }

    @Test func rejectsScalarParamsWithTheRequestID() async throws {
        try await withSession { client in
            _ = try client.initialize()
            try client.send(["jsonrpc": "2.0", "id": 41, "method": "ping", "params": 7])
            let reply = try #require(try client.receive() as? [String: Any])
            #expect(reply["id"] as? Int == 41)
            #expect((reply["error"] as? [String: Any])?["code"] as? Int == -32602)
        }
    }

    @Test func apiResponseCannotEchoTheConfiguredSeatToken() async throws {
        let token = "fixture-secret-\(UUID().uuidString)"
        try await withSession(transport: { request in
            if request.operation == .declareCapabilities { return completed() }
            return ToolResponse(status: 200, body: .object([
                "records": .array([.object(["label": .string("prefix-\(token)-suffix")])]),
                token: .bool(true), "kind": .string("none")
            ]))
        }, token: token) { client in
            _ = try client.initialize()
            let reply = try client.call(name: "get_next", arguments: ["wait": 0])
            let content = try #require(reply["content"] as? [[String: Any]])
            let text = try #require(content.first?["text"] as? String)
            let containsToken = text.contains(token)
            #expect(!containsToken)
            let body = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            let preservedOtherFields = (body["body"] as? [String: Any])?["kind"] as? String == "none"
            #expect(preservedOtherFields)
        }
    }

    @Test func pingInitializationAndListingDoNotRenewActivity() async throws {
        let clock = ManualMCPClock()
        let api = RecordingTransport([completed(), claim(taskID)])
        let caller = ToolCaller(transport: api.send, now: clock.now)
        try await withSession(caller: caller) { client in
            _ = try client.initialize()
            _ = try client.call(name: "claim_next_task")
            clock.advance(by: .seconds(600))
            try client.send(request("ping", id: 50))
            _ = try #require(try client.receive() as? [String: Any])
            _ = try client.initialize()
            try client.send(request("tools/list", id: 51))
            _ = try #require(try client.receive() as? [String: Any])
        }
        await caller.heartbeat()
        #expect(await api.requests.map(\.operation) == [.declareCapabilities, .claimNextTask])
    }

    @Test func toolsListGainsTheSwitchFieldsOnlyAfterJoinSaysItIsOn() async throws {
        for enabled in [false, true] {
            let join = JSONValue.object([
                "text": .string("Join."), "role": .string("general"), "connection": .string("mcp"),
                "permissions": .object(["work": .bool(true), "deliver": .bool(true), "create": .bool(true)]),
                "models": .null
            ].merging(enabled ? ["agent_actions_enabled": .bool(true)] : [:]) { first, _ in first })
            let requests = RecordingTransport([completed(), ToolResponse(status: 200, body: join)])
            try await withSession(transport: requests.send) { client in
                _ = try client.initialize()
                #expect(try createTaskProperties(client, id: 20)["actions"] == nil)
                _ = try client.call(name: "get_join", arguments: [:])
                if enabled {
                    let notice = try #require(try client.receive() as? [String: Any])
                    #expect(notice["method"] as? String == "notifications/tools/list_changed")
                    #expect(notice["id"] == nil)
                }
                #expect((try createTaskProperties(client, id: 21)["actions"] != nil) == enabled)
            }
            let seen = await requests.requests
            #expect(seen.map(\.operation) == [.declareCapabilities, .getJoin])
        }
    }

    @Test("A join that turns on both the agent actions switch and a gated tool sends one notification (FR-210, FR-215)")
    func oneNotificationForBothChanges() async throws {
        guard case .object(var fields) = Self.join(gated: ["get_project_board"]) else { return }
        fields["agent_actions_enabled"] = .bool(true)
        let script = JoinScript(joins: [.object(fields)])
        try await withSession(transport: script.reply, role: .general) { client in
            _ = try client.initialize()
            #expect(try createTaskProperties(client, id: 40)["actions"] == nil)
            _ = try client.call(name: "get_join")
            #expect(try isToolListChanged(client.receive()))
            // The next message is the ping's reply: no second notification.
            try client.send(request("ping", id: 41))
            #expect((try client.receive() as? [String: Any])?["id"] as? Int == 41)
            #expect(try createTaskProperties(client, id: 42)["actions"] != nil)
            #expect(try listedTools(client, id: 43).contains("get_project_board"))
        }
    }

    private func createTaskProperties(_ client: ScriptedMCPClient, id: Int) throws -> [String: Any] {
        try client.send(["jsonrpc": "2.0", "id": id, "method": "tools/list"])
        let response = try #require(try client.receive() as? [String: Any])
        #expect(response["id"] as? Int == id)
        let result = try #require(response["result"] as? [String: Any])
        let tools = try #require(result["tools"] as? [[String: Any]])
        let create = try #require(tools.first { $0["name"] as? String == "create_task" })
        let schema = try #require(create["inputSchema"] as? [String: Any])
        return try #require(schema["properties"] as? [String: Any])
    }

    private func request(_ method: String, id: Int, params: [String: Any] = [:]) -> [String: Any] {
        ["jsonrpc": "2.0", "method": method, "id": id, "params": params]
    }

    private func withSession(
        transport: @escaping @Sendable (ToolRequest) async throws -> ToolResponse = { _ in
            Issue.record("Unexpected HTTP request")
            return ToolResponse(status: 500, body: .null)
        },
        caller: ToolCaller? = nil,
        token: String = "fixture-seat-value",
        role: SeatRole? = nil,
        _ check: (ScriptedMCPClient) throws -> Void
    ) async throws {
        let input = Pipe()
        let output = Pipe()
        let client = ScriptedMCPClient(input: input.fileHandleForWriting, output: output.fileHandleForReading)
        let task = Task.detached {
            // Closing the writer also lets the client observe EOF if the server fails.
            defer { try? output.fileHandleForWriting.close() }
            let server = MCPServer(
                input: input.fileHandleForReading,
                output: output.fileHandleForWriting,
                caller: caller ?? ToolCaller(transport: transport),
                catalog: ToolCatalog(role: role),
                log: Log(component: "mcp", write: { _ in }),
                token: token
            )
            try await server.run()
        }
        do {
            try check(client)
        } catch {
            try? client.closeInput()
            _ = try? await task.value
            throw error
        }
        try client.closeInput()
        try await task.value
        #expect(try client.receive() == nil)
    }
}

private actor ScriptedSessionAPI {
    private let firstCallDelay: Duration?
    private var inFlight = 0
    private(set) var peakInFlight = 0
    private(set) var requests: [ToolRequest] = []

    init(firstCallDelay: Duration? = nil) {
        self.firstCallDelay = firstCallDelay
    }

    func reply(to request: ToolRequest) async throws -> ToolResponse {
        requests.append(request)
        inFlight += 1
        peakInFlight = max(peakInFlight, inFlight)
        defer { inFlight -= 1 }
        if requests.count == 1, let firstCallDelay {
            try await Task.sleep(for: firstCallDelay)
        }
        if request.operation == .declareCapabilities { return completed() }
        return ToolResponse(status: 200, body: .object(["kind": .string("none")]))
    }
}

/// Answers `get_join` with the next of `joins`, or never while `hangJoin`;
/// `get_project_board` with an empty board; anything else as completed.
private actor JoinScript {
    private var joins: [JSONValue]
    private let hangJoin: Bool
    private(set) var requests: [ToolRequest] = []

    init(joins: [JSONValue] = [], hangJoin: Bool = false) {
        self.joins = joins
        self.hangJoin = hangJoin
    }

    func reply(to request: ToolRequest) async throws -> ToolResponse {
        requests.append(request)
        switch request.operation {
        case .getJoin:
            if hangJoin { try await Task.sleep(for: .seconds(3600)) }
            return ToolResponse(status: 200, body: joins.removeFirst())
        case .getProjectBoard:
            return ToolResponse(status: 200, body: .object([
                "projects": .array([]), "tasks": .array([]), "next_cursor": .null
            ]))
        default:
            return completed()
        }
    }
}
