import Foundation
import LeverageKit

struct ToolDefinition: Sendable {
    let operation: ContractOperation
    var name: String { operation.rawValue }
    let description: String
    let inputSchema: [String: JSONValue]
    /// The input schema while the API's agent actions switch is on, when it
    /// differs (FR-210). `inputSchema` is the schema while it is off.
    var agentActionsInputSchema: [String: JSONValue]?

    var wireValue: JSONRPC.Object {
        ["name": name, "description": description, "inputSchema": inputSchema.mapValues(\.foundationValue)]
    }

    /// The tool as the API's agent actions switch shows it.
    func switched(agentActions: Bool) -> ToolDefinition {
        guard agentActions, let agentActionsInputSchema else { return self }
        return ToolDefinition(operation: operation, description: description, inputSchema: agentActionsInputSchema)
    }
}

struct ToolCatalog: Sendable {
    /// The tools while the API's agent actions switch is off, as they were
    /// before it existed.
    let tools: [ToolDefinition]
    let capabilities: [SeatCapability] = [.mention, .proposeSolutions]

    init(role: SeatRole? = nil) {
        if let role {
            tools = Self.all.filter { $0.roles.contains(role) }.map(\.definition)
        } else {
            tools = Self.all.map(\.definition)
        }
    }

    /// The tools to list: with the switch on, the fields it adds appear.
    func tools(agentActions: Bool) -> [ToolDefinition] {
        tools.map { $0.switched(agentActions: agentActions) }
    }

    func tool(named name: String) -> ToolDefinition? {
        tools.first { $0.name == name }
    }

    private static let all: [(definition: ToolDefinition, roles: [SeatRole])] = AgentTools.all.map { tool in
        let operation = ContractOperation(rawValue: tool.id)!
        let schema = inputSchema(tool.inputSchema, for: operation)
        let switched = tool.agentActionsInputSchema.map { inputSchema($0, for: operation) }

        let description = operation == .startAction
            ? tool.summary + " Call this tool before carrying out the action."
            : tool.summary
        return (ToolDefinition(operation: operation, description: description, inputSchema: schema,
                               agentActionsInputSchema: switched), tool.roles)
    }

    private static func inputSchema(_ text: String, for operation: ContractOperation) -> [String: JSONValue] {
        // These documents are checked by the generator and contain only
        // contracts compiled into this binary.
        var schema = try! LeverageJSON.decoder().decode([String: JSONValue].self, from: Data(text.utf8))
        var properties = schema["properties"]?.objectValue ?? [:]
        if operation.method == .post {
            properties["idempotency_key"] = .object([
                "type": .string("string"), "minLength": .number(1), "maxLength": .number(128),
                "pattern": .string("^[A-Za-z0-9_-]+$"),
                "description": .string("Reuse the returned key when retrying the same command.")
            ])
        }
        // The bundled MCP client always asks for its own join instructions.
        if operation == .getJoin { properties.removeValue(forKey: "connection") }
        if operation == .getNext {
            properties["wait"] = .object([
                "type": .string("integer"), "minimum": .number(0), "maximum": .number(Double(NextWait.maximum)),
                "default": .number(Double(NextWait.defaultSeconds))
            ])
        }
        schema["properties"] = .object(properties)
        return schema
    }
}

enum NextWait {
    static let maximum = 30
    static let defaultSeconds = 20
}
