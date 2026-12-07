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
}
