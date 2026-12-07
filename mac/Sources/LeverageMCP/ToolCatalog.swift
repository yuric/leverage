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

    /// The seven calls of Manage agents (FR-208, FR-209, proposed). They are
    /// listed only for a seat whose join read carries its limits.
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

    /// `join` is the seat's own join read. Without it, or with neither of its
    /// agent management fields (the server switch is off), the list is what
    /// it was before Manage agents.
    init(role: SeatRole? = nil, join: JoinInstructions? = nil) {
        self.init(role: role, managing: join?.manageAgents != nil, added: join?.addedBySeatID != nil)
    }

    /// `managing`: the seat's join instructions carry Manage agents;
    /// `added`: they name the seat that added it. Both false is the list as
    /// it was before Manage agents.
    init(role: SeatRole?, managing: Bool, added: Bool) {
        tools = Self.all
            .filter { role == nil || $0.roles.contains(role!) }
            .filter { managing || !Self.agentManagementTools.contains($0.definition.operation) }
            .filter { !added || !Self.reviewAndJobTools.contains($0.definition.operation) }
            .map(\.definition)
    }

    func tool(named name: String) -> ToolDefinition? {
        tools.first { $0.name == name }
    }

    private static let all: [(definition: ToolDefinition, roles: [SeatRole])] = AgentTools.all.map { tool in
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
