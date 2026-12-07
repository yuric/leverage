import Foundation
import LeverageKit
import LeverageTestSupport
import Testing
@testable import LeverageMCP

/// Manage agents on the MCP server (FR-208, FR-209, proposed): its seven
/// tools are listed only when the join read carries the seat's limits, and a
/// seat another seat added lists no review or job tool.
struct ManageAgentsToolsTests {
    private static let limits = ManageAgents(roles: [.builder], credentialIDs: [], providers: [], mostAtOnce: 2)
    private static let management = ToolCatalog.agentManagementTools.map(\.rawValue).sorted()
    private static let reviewAndJob = [
        "claim_next_review", "heartbeat_review", "release_review", "get_review_briefing",
        "acknowledge_review_briefing", "give_verdict", "claim_next_job", "submit_job_result",
    ]

    private func join(manage: ManageAgents? = nil, addedBy: UUID? = nil) -> JoinInstructions {
        JoinInstructions(
            text: "t", role: .general, connection: .mcp, manageAgents: manage, addedBySeatID: addedBy)
    }

    private func names(_ catalog: ToolCatalog) -> [String] { catalog.tools.map(\.name) }

    @Test("with neither field in the join read the list is what it was")
    func neither() {
        let plain = names(ToolCatalog(role: .general, join: join()))
        #expect(plain == names(ToolCatalog(role: .general)))
        #expect(plain == names(ToolCatalog()).filter { name in
            ToolCatalog(role: .general).tool(named: name) != nil })
        #expect(Self.management.allSatisfy { !plain.contains($0) })
        #expect(Self.reviewAndJob.allSatisfy { plain.contains($0) })
    }

    @Test("the seven tools are listed when the join read has manage_agents, for every role")
    func managing() {
        #expect(Self.management.count == 7)
        for role in SeatRole.allCases {
            let catalog = ToolCatalog(role: role, join: join(manage: Self.limits))
            #expect(Self.management.allSatisfy { catalog.tool(named: $0) != nil })
        }
        let all = ToolCatalog(join: join(manage: Self.limits))
        #expect(all.tools.count == ToolCatalog().tools.count + 7)
    }

    @Test("a seat another seat added lists no review or job tool, and keeps the rest")
    func added() {
        let catalog = ToolCatalog(role: .general, join: join(addedBy: UUID()))
        #expect(Self.reviewAndJob.allSatisfy { catalog.tool(named: $0) == nil })
        #expect(catalog.tool(named: "claim_next_task") != nil)
        #expect(catalog.tool(named: "get_join") != nil)
        #expect(Self.management.allSatisfy { catalog.tool(named: $0) == nil })
    }

    @Test("a seat that was added and also manages lists the management tools and no review or job tool")
    func both() {
        let catalog = ToolCatalog(role: .general, join: join(manage: Self.limits, addedBy: UUID()))
        #expect(Self.management.allSatisfy { catalog.tool(named: $0) != nil })
        #expect(Self.reviewAndJob.allSatisfy { catalog.tool(named: $0) == nil })
    }


    /// A stand-in API: counts every call, answers the capability
    /// declaration, answers `get_join` with `join` and anything else with
    /// `other`.
    private static func transport(
        calls: Counter, join: JSONValue, other: JSONValue = .object([:])
    ) -> @Sendable (ToolRequest) async throws -> ToolResponse {
        { request in
            _ = calls.next()
            switch request.operation {
            case .declareCapabilities: return ToolResponse(status: 200, body: .object(["outcome": .string("completed")]))
            case .getJoin: return ToolResponse(status: 200, body: join)
            default: return ToolResponse(status: 200, body: other)
            }
        }
    }

    private static let switchOffJoin: JSONValue = .object([
        "text": .string("t"), "role": .string("general"), "connection": .string("mcp")])

    private static var managingJoin: JSONValue {
        .object([
            "text": .string("t"), "role": .string("general"), "connection": .string("mcp"),
            "manage_agents": .object([
                "roles": .array([.string("builder")]), "credential_ids": .array([]), "providers": .array([]),
                "most_at_once": .number(2)])])
    }

    private static var addedJoin: JSONValue {
        .object([
            "text": .string("t"), "role": .string("general"), "connection": .string("mcp"),
            "added_by_seat_id": .string(UUID().uuidString.lowercased())])
    }

    /// A session against `transport`, driven by `drive`.
    private func session(
        transport: @escaping @Sendable (ToolRequest) async throws -> ToolResponse, log: Log = Log(component: "mcp", write: { _ in }),
        drive: (ScriptedMCPClient) throws -> Void
    ) async throws {
        let input = Pipe()
        let output = Pipe()
        let client = ScriptedMCPClient(input: input.fileHandleForWriting, output: output.fileHandleForReading)
        let task = Task.detached {
            defer { try? output.fileHandleForWriting.close() }
            let server = MCPServer(
                input: input.fileHandleForReading, output: output.fileHandleForWriting,
                caller: ToolCaller(transport: transport), catalog: ToolCatalog(role: .general), log: log,
                token: "fixture-seat-value", role: .general)
            try await server.run()
        }
        _ = try client.initialize(protocolVersion: "2025-06-18")
        try drive(client)
        try client.closeInput()
        try await task.value
    }

    private func list(_ client: ScriptedMCPClient, id: Int) throws -> [String] {
        try client.send(["jsonrpc": "2.0", "method": "tools/list", "id": id, "params": [String: Any]()])
        let response = try #require(try client.receive() as? [String: Any])
        let tools = try #require((response["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        return tools.compactMap { $0["name"] as? String }
    }

    @Test("tools/list makes no call of its own: before any join read, and with the switch off, it is the plain list")
    func listMakesNoCall() async throws {
        let calls = Counter()
        let plain = names(ToolCatalog(role: .general))
        try await session(transport: Self.transport(calls: calls, join: Self.switchOffJoin)) { client in
            #expect(try list(client, id: 7) == plain)
            #expect(calls.count == 0)
            let reply = try client.call(name: "get_join")
            #expect(reply["isError"] as? Bool == false)
            // With the switch off the join read has neither field: no
            // list_changed, and the list stays the plain one.
            #expect(try list(client, id: 8) == plain)
            #expect(Self.management.allSatisfy { !plain.contains($0) })
        }
        #expect(calls.count == 2)  // the declaration and get_join, never tools/list
    }

    @Test("a join read with manage_agents sends list_changed once, and the seven tools are then listed and callable")
    func joinAddsTheTools() async throws {
        let calls = Counter()
        try await session(transport: Self.transport(calls: calls, join: Self.managingJoin)) { client in
            let before = try list(client, id: 7)
            #expect(Self.management.allSatisfy { !before.contains($0) })
            try client.send(["jsonrpc": "2.0", "id": 20, "method": "tools/call", "params": ["name": "get_join", "arguments": [String: Any]()]])
            _ = try client.receive()
            let note = try #require(try client.receive() as? [String: Any])
            #expect(note["method"] as? String == "notifications/tools/list_changed")
            #expect(note["id"] == nil)
            let listed = try list(client, id: 8)
            #expect(Self.management.allSatisfy { listed.contains($0) })
            // Reading the same join again changes nothing: no second notice.
            let again = try client.call(name: "get_join")
            #expect(again["isError"] as? Bool == false)
            let reply = try client.call(name: "list_agents")
            #expect(reply["isError"] as? Bool == false)
        }
    }

    @Test("a join read naming the adding seat removes every review and job tool")
    func addedLosesJudgingTools() async throws {
        try await session(transport: Self.transport(calls: Counter(), join: Self.addedJoin)) { client in
            try client.send(["jsonrpc": "2.0", "id": 20, "method": "tools/call", "params": ["name": "get_join", "arguments": [String: Any]()]])
            _ = try client.receive()
            let note = try #require(try client.receive() as? [String: Any])
            #expect(note["method"] as? String == "notifications/tools/list_changed")
            let listed = try list(client, id: 8)
            #expect(Self.reviewAndJob.allSatisfy { !listed.contains($0) })
            #expect(listed.contains("claim_next_task"))
        }
    }

    @Test("a connect_agent answer reaches the agent, and its seat token and landing prompt are in no log line")
    func logsNeverCarryTheAnswer() async throws {
        let token = "lvs_" + String(repeating: "A1_-", count: 10) + "xyz"
        #expect(token.count == 4 + 43)
        let body: JSONValue = .object([
            "seat_token": .string(token), "text": .string("Join with \(token) at the address.")])
        let lines = LockedLines()
        let transport = Self.transport(calls: Counter(), join: Self.managingJoin, other: body)
        try await session(transport: transport, log: Log(component: "mcp", write: { lines.add($0) })) { client in
            try client.send(["jsonrpc": "2.0", "id": 20, "method": "tools/call", "params": ["name": "get_join", "arguments": [String: Any]()]])
            _ = try client.receive()
            _ = try client.receive()
            let reply = try client.call(name: "connect_agent", arguments: ["name": "helper", "role": "builder"])
            let content = try #require(reply["content"] as? [[String: Any]])
            #expect((content.first?["text"] as? String)?.contains(token) == true)
        }
        #expect(lines.all.allSatisfy { !$0.contains(token) && !$0.contains(String(token.dropFirst(4))) })
        let line = "answer {\"seat_token\":\"\(token)\"}"
        #expect(!Redaction.redact(line).contains(token))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    var count: Int { lock.withLock { value } }
}

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}
