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
    private let role: SeatRole?

    /// The seven calls of Manage agents (FR-208, FR-209). They are listed
    /// only for a seat whose join read carries its limits.
    static let agentManagementTools: Set<ContractOperation> = [
        .connectAgent, .listAgents, .changeAgent, .pauseAgent, .resumeAgent, .removeAgent,
        .issueAgentLandingPrompt,
    ]

    /// The calls a seat that another seat added never lists: it builds, and
    /// takes no review and no job (FR-208).
    static let reviewAndJobTools: Set<ContractOperation> = [
        .claimNextReview, .heartbeatReview, .releaseReview, .getReviewBriefing,
        .acknowledgeReviewBriefing, .giveVerdict, .claimNextJob, .submitJobResult,
    ]

    /// The role's tools. A gated tool (`GatedAgentTools`: a whole operation
    /// behind a server setting that is off by default, marked
    /// `x-leverage-gated`) is added only when `gatedOperations`, from the
    /// agent's join instructions, names it, so the catalog is unchanged while
    /// the setting is off (FR-215). `managing`: the join instructions carry
    /// Manage agents, which adds its seven calls; `added`: they name the seat
    /// that added this one, which takes away every review and job call
    /// (FR-208). All three empty or false is the list as it was before.
    init(role: SeatRole? = nil, gatedOperations: Set<String> = [], managing: Bool = false, added: Bool = false) {
        self.role = role
        let entries = Self.all + Self.gated.filter { gatedOperations.contains($0.definition.name) }
        tools = entries
            .filter { role == nil || $0.roles.contains(role!) }
            .filter { managing || !Self.agentManagementTools.contains($0.definition.operation) }
            .filter { !added || !Self.reviewAndJobTools.contains($0.definition.operation) }
            .map(\.definition)
    }

    /// `join` is the seat's own join read. With none of its fields that
    /// change the tools, the list is what it was before them.
    init(role: SeatRole? = nil, join: JoinInstructions?) {
        self.init(
            role: role, gatedOperations: Set(join?.gatedOperations ?? []),
            managing: join?.manageAgents != nil, added: join?.addedBySeatID != nil)
    }

    /// The tools to list: with the switch on, the fields it adds appear.
    func tools(agentActions: Bool) -> [ToolDefinition] {
        tools.map { $0.switched(agentActions: agentActions) }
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

    /// The same role's catalog as the latest join instructions show it.
    func applying(_ fields: ToolCaller.JoinFields) -> ToolCatalog {
        ToolCatalog(
            role: role, gatedOperations: fields.gatedOperations, managing: fields.managing, added: fields.added)
    }

    func tool(named name: String) -> ToolDefinition? {
        tools.first { $0.name == name }
    }

    private static let all = AgentTools.all.map(entry)
    private static let gated = GatedAgentTools.all.map(entry)

    /// A generated tool as the MCP server lists it, with its schema for the
    /// agent actions switch on where that differs (FR-210); a gated tool
    /// gets both too.
    private static func entry(_ tool: AgentTool) -> (definition: ToolDefinition, roles: [SeatRole]) {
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
        // contracts compiled into this binary. The Wait kind (FR-222) is
        // behind a server switch this binary cannot read, so the tool never
        // offers it; an agent that calls the HTTP API directly may still name
        // one while the switch is on.
        var schema = ToolCatalog.withoutWaitKind(
            try! LeverageJSON.decoder().decode([String: JSONValue].self, from: Data(text.utf8)))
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
