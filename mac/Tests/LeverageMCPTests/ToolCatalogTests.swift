import Foundation
import LeverageKit
import Testing
@testable import LeverageMCP

struct ToolCatalogTests {
    /// The generated tools a session lists without the join read's Manage agents.
    static let defaultTools = AgentTools.all.filter {
        !ToolCatalog.agentManagementTools.contains(ContractOperation(rawValue: $0.id)!)
    }

    @Test func catalogMatchesGeneratedAgentToolsAndAddsControlArguments() throws {
        let catalog = ToolCatalog()
        #expect(catalog.tools.count == 41)
        #expect(catalog.tools.map(\.name) == Self.defaultTools.map(\.id))
        #expect(Set(catalog.tools.map(\.name)).count == 41)
        for tool in catalog.tools {
            #expect(tool.name.range(of: "^[a-z_]{1,64}$", options: .regularExpression) != nil)
            #expect(tool.inputSchema["type"] == .string("object"))
            let properties = try #require(tool.inputSchema["properties"]?.objectValue)
            #expect((properties["idempotency_key"] != nil) == (tool.operation.method == .post))
            #expect(tool.inputSchema["required"]?.arrayValue?.contains(.string("idempotency_key")) == false)
            #expect((properties["wait"] != nil) == (tool.operation == .getNext))
        }
        let next = try #require(catalog.tool(named: "get_next"))
        let wait = next.inputSchema["properties"]?["wait"]
        #expect(wait?["minimum"] == .number(0))
        #expect(wait?["maximum"] == .number(30))
        #expect(wait?["default"] == .number(20))
        let start = try #require(catalog.tool(named: "start_action"))
        #expect(start.description.contains("before carrying out"))
        let comment = try #require(catalog.tool(named: "add_comment"))
        #expect(comment.operation.path == "/v1/tasks/{id}/comments")
        #expect(comment.inputSchema["required"]?.arrayValue?.contains(.string("id")) == true)
        #expect(comment.inputSchema["required"]?.arrayValue?.contains(.string("text")) == true)
        #expect(comment.inputSchema["properties"]?["text"]?["maxLength"] == .number(4000))
    }

    @Test func commentToolExplainsWhenItKeepsTheClaim() throws {
        let comment = try #require(ToolCatalog().tool(named: "add_comment"))
        #expect(comment.description.contains("When \"Commenting keeps a task claimed\" is on"))
        #expect(comment.description.contains("the builder's comment renews its claim like a heartbeat"))
    }

    @Test(arguments: SeatRole.allCases)
    func roleLimitsListingAndLookup(role: SeatRole) {
        let catalog = ToolCatalog(role: role)
        let names = Self.defaultTools.filter { $0.roles.contains(role) }.map(\.id)
        #expect(catalog.tools.map(\.name) == names)
        if role == .builder { #expect(names.count == 33) }
        #expect((catalog.tool(named: "add_comment") != nil) == [.builder, .reviewer, .general].contains(role))
        #expect(catalog.capabilities == [.mention, .proposeSolutions])
        for name in ["get_chat", "start_mention", "get_mention", "reply_to_mention", "report_mention_cost", "fail_mention"] {
            #expect(catalog.tool(named: name) != nil)
        }
        for tool in Self.defaultTools {
            #expect((catalog.tool(named: tool.id) != nil) == names.contains(tool.id))
        }
    }

    /// FR-215 behind LEVERAGE_BOARD_READ_ENABLED: while the join
    /// instructions name no gated operation, every role's catalog is the
    /// one it was, without Read the board.
    @Test(arguments: [nil] + SeatRole.allCases.map(Optional.some))
    func gatedToolIsListedOnlyWhenTheJoinInstructionsNameIt(role: SeatRole?) throws {
        #expect(GatedAgentTools.all.map(\.id) == ["get_project_board"])
        #expect(!AgentTools.all.contains { $0.id == "get_project_board" })
        let off = ToolCatalog(role: role, gatedOperations: [])
        #expect(off.tools.map(\.name) == ToolCatalog(role: role).tools.map(\.name))
        #expect(off.tool(named: "get_project_board") == nil)
        #expect(ToolCatalog(role: role, gatedOperations: ["some_other_operation"]).tools.count == off.tools.count)

        let on = ToolCatalog(role: role, gatedOperations: ["get_project_board"])
        #expect(on.tools.map(\.name) == off.tools.map(\.name) + ["get_project_board"])
        let board = try #require(on.tool(named: "get_project_board"))
        #expect(board.operation.method == .get)
        #expect(board.inputSchema["properties"]?["project_id"] != nil)
        #expect(board.inputSchema["properties"]?["cursor"] != nil)
        #expect(off.adding(gated: ["get_project_board"]).tools.map(\.name) == on.tools.map(\.name))
    }
}
