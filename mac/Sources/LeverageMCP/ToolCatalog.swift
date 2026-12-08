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
    private let role: SeatRole?

    /// The role's tools. A gated tool (`GatedAgentTools`: a whole operation
    /// behind a server setting that is off by default, marked
    /// `x-leverage-gated`) is added only when `gatedOperations`, from the
    /// agent's join instructions, names it, so the catalog is unchanged while
    /// the setting is off (FR-215).
    init(role: SeatRole? = nil, gatedOperations: Set<String> = []) {
        self.role = role
        let entries = Self.all + Self.gated.filter { gatedOperations.contains($0.definition.name) }
        if let role {
            tools = entries.filter { $0.roles.contains(role) }.map(\.definition)
        } else {
            tools = entries.map(\.definition)
        }
    }

    /// A schema without the Wait tag kind: any `enum` that is exactly Blocked,
    /// Warning and Wait, wherever the schema nests it.
    static func withoutWaitKind(_ schema: [String: JSONValue]) -> [String: JSONValue] {
        let kinds: Set<JSONValue> = [.string("blocked"), .string("warning"), .string("wait")]
        func strip(_ value: JSONValue) -> JSONValue {
            switch value {
            case .object(let object):
                return .object(object.reduce(into: [:]) { result, entry in
                    if entry.key == "enum", case .array(let listed) = entry.value, Set(listed) == kinds {
                        result["enum"] = .array(listed.filter { $0 != .string("wait") })
                    } else {
                        result[entry.key] = strip(entry.value)
                    }
                })
            case .array(let items):
                return .array(items.map(strip))
            default:
                return value
            }
        }
        guard case .object(let stripped) = strip(.object(schema)) else { return schema }
        return stripped
    }

    /// The same role's catalog with the gated operations the join
    /// instructions named.
    func adding(gated operations: Set<String>) -> ToolCatalog {
        ToolCatalog(role: role, gatedOperations: operations)
    }

    func tool(named name: String) -> ToolDefinition? {
        tools.first { $0.name == name }
    }

    private static let all = AgentTools.all.map(entry)
    private static let gated = GatedAgentTools.all.map(entry)

    private static func entry(_ tool: AgentTool) -> (definition: ToolDefinition, roles: [SeatRole]) {
        // These documents are checked by the generator and contain only
        // contracts compiled into this binary.
        let operation = ContractOperation(rawValue: tool.id)!
        // The Wait kind (FR-222) is behind a server switch this binary cannot
        // read, so the tool never offers it; an agent that calls the HTTP
        // API directly may still name one while the switch is on.
        var schema = ToolCatalog.withoutWaitKind(
            try! LeverageJSON.decoder().decode([String: JSONValue].self, from: Data(tool.inputSchema.utf8)))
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
