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

    @Test("the session lists tools by the join read, and keeps the plain list when the read fails")
    func sessionList() async throws {
        let withLimits = try await listed(role: .general, read: { self.join(manage: Self.limits) })
        #expect(Self.management.allSatisfy { withLimits.contains($0) })
        let failed = try await listed(role: .general, read: { nil })
        #expect(Self.management.allSatisfy { !failed.contains($0) })
        #expect(failed == names(ToolCatalog(role: .general)))
        let unread = try await listed(role: .general, read: nil)
        #expect(unread == failed)
        let added = try await listed(role: .general, read: { self.join(addedBy: UUID()) })
        #expect(Self.reviewAndJob.allSatisfy { !added.contains($0) })
    }

    @Test("with the server switch off the join read has neither field, and the session lists none of the seven")
    func switchOff() async throws {
        let off = try LeverageJSON.decoder().decode(
            JoinInstructions.self,
            from: Data(#"{"text":"t","role":"general","connection":"mcp","permissions":{"work":true,"deliver":true,"create":true},"models":[]}"#.utf8))
        #expect(off.manageAgents == nil && off.addedBySeatID == nil)
        let listed = try await listed(role: .general, read: { off })
        #expect(Self.management.allSatisfy { !listed.contains($0) })
        #expect(listed == names(ToolCatalog(role: .general)))
    }

    @Test("the session reads the join once, and again only after a read that failed")
    func readsOnce() async throws {
        let reads = Counter()
        let input = Pipe()
        let output = Pipe()
        let client = ScriptedMCPClient(input: input.fileHandleForWriting, output: output.fileHandleForReading)
        let task = Task.detached {
            defer { try? output.fileHandleForWriting.close() }
            let server = MCPServer(
                input: input.fileHandleForReading, output: output.fileHandleForWriting,
                caller: ToolCaller(transport: { _ in ToolResponse(status: 500, body: .null) }),
                catalog: ToolCatalog(role: .general), log: Log(component: "mcp", write: { _ in }),
                token: "fixture-seat-value", role: .general,
                joinRead: { reads.next() == 1 ? nil : JoinInstructions(text: "t", role: .general, connection: .mcp) })
            try await server.run()
        }
        _ = try client.initialize(protocolVersion: "2025-06-18")
        for id in 7...9 {
            try client.send(["jsonrpc": "2.0", "method": "tools/list", "id": id, "params": [String: Any]()])
            _ = try client.receive()
        }
        try client.closeInput()
        try await task.value
        #expect(reads.count == 2)
    }

    @Test("a connect_agent answer reaches the agent, and its seat token and landing prompt are in no log line")
    func logsNeverCarryTheAnswer() async throws {
        let token = "lvs_" + String(repeating: "A1_-", count: 10) + "xyz"
        #expect(token.count == 4 + 43)
        let body: JSONValue = .object([
            "seat_token": .string(token), "text": .string("Join with \(token) at the address.")])
        let lines = LockedLines()
        let input = Pipe()
        let output = Pipe()
        let client = ScriptedMCPClient(input: input.fileHandleForWriting, output: output.fileHandleForReading)
        let task = Task.detached {
            defer { try? output.fileHandleForWriting.close() }
            let server = MCPServer(
                input: input.fileHandleForReading, output: output.fileHandleForWriting,
                caller: ToolCaller(transport: { _ in ToolResponse(status: 200, body: body) }),
                catalog: ToolCatalog(role: .general), log: Log(component: "mcp", write: { lines.add($0) }),
                token: "fixture-seat-value", role: .general,
                joinRead: { JoinInstructions(text: "t", role: .general, connection: .mcp, manageAgents: Self.limits) })
            try await server.run()
        }
        _ = try client.initialize(protocolVersion: "2025-06-18")
        try client.send(["jsonrpc": "2.0", "method": "tools/list", "id": 7, "params": [String: Any]()])
        _ = try client.receive()
        let reply = try client.call(name: "connect_agent", arguments: ["name": "helper", "role": "builder"])
        let content = try #require(reply["content"] as? [[String: Any]])
        #expect((content.first?["text"] as? String)?.contains(token) == true)
        try client.closeInput()
        try await task.value
        #expect(lines.all.allSatisfy { !$0.contains(token) && !$0.contains(String(token.dropFirst(4))) })
        let line = "answer {\"seat_token\":\"\(token)\"}"
        #expect(!Redaction.redact(line).contains(token))
    }

    private func listed(
        role: SeatRole, read: (@Sendable () async -> JoinInstructions?)?
    ) async throws -> [String] {
        let input = Pipe()
        let output = Pipe()
        let client = ScriptedMCPClient(input: input.fileHandleForWriting, output: output.fileHandleForReading)
        let task = Task.detached {
            defer { try? output.fileHandleForWriting.close() }
            let server = MCPServer(
                input: input.fileHandleForReading, output: output.fileHandleForWriting,
                caller: ToolCaller(transport: { _ in ToolResponse(status: 500, body: .null) }),
                catalog: ToolCatalog(role: role), log: Log(component: "mcp", write: { _ in }),
                token: "fixture-seat-value", role: role, joinRead: read)
            try await server.run()
        }
        _ = try client.initialize(protocolVersion: "2025-06-18")
        try client.send(["jsonrpc": "2.0", "method": "tools/list", "id": 7, "params": [String: Any]()])
        let response = try #require(try client.receive() as? [String: Any])
        let tools = try #require((response["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        try client.closeInput()
        try await task.value
        return tools.compactMap { $0["name"] as? String }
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
