import Foundation
import LeverageKit

struct ToolDefinition: Sendable {
    let operation: ContractOperation
    var name: String { operation.rawValue }
    let description: String
    let inputSchema: [String: JSONValue]

    var wireValue: JSONRPC.Object {
        ["name": name, "description": description, "inputSchema": inputSchema.mapValues(\.foundationValue)]
    }
}

struct ToolCatalog: Sendable {
    let tools: [ToolDefinition]
    let capabilities: [SeatCapability] = [.mention, .proposeSolutions]

    /// The role's tools. A gated tool (`GatedAgentTools`, an operation
    /// behind a server setting that is off by default) is added only when
    /// `gatedOperations`, read from the join instructions, names it, so the
    /// catalog is unchanged while the setting is off (FR-215).
    init(role: SeatRole? = nil, gatedOperations: Set<String> = []) {
        let entries = Self.all + Self.gated.filter { gatedOperations.contains($0.definition.name) }
        if let role {
            tools = entries.filter { $0.roles.contains(role) }.map(\.definition)
        } else {
            tools = entries.map(\.definition)
        }
    }

    func tool(named name: String) -> ToolDefinition? {
        tools.first { $0.name == name }
    }

    /// Whether the join instructions could add a tool for this role.
    static func hasGatedTools(for role: SeatRole?) -> Bool {
        gated.contains { entry in role.map { entry.roles.contains($0) } ?? true }
    }

    /// Whether `name` is a gated tool, which is looked up again in the
    /// join instructions before a call.
    static func isGated(_ name: String) -> Bool {
        gated.contains { $0.definition.name == name }
    }

    private static let all = AgentTools.all.map(entry)
    private static let gated = GatedAgentTools.all.map(entry)

    private static func entry(_ tool: AgentTool) -> (definition: ToolDefinition, roles: [SeatRole]) {
        // These documents are checked by the generator and contain only
        // contracts compiled into this binary.
        let operation = ContractOperation(rawValue: tool.id)!
        var schema = try! LeverageJSON.decoder().decode([String: JSONValue].self, from: Data(tool.inputSchema.utf8))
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

        let description = operation == .startAction
            ? tool.summary + " Call this tool before carrying out the action."
            : tool.summary
        return (ToolDefinition(operation: operation, description: description, inputSchema: schema), tool.roles)
    }
}

enum NextWait {
    static let maximum = 30
    static let defaultSeconds = 20
}
