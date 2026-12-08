import Foundation
import LeverageKit

struct ToolResult: Sendable {
    let response: ToolResponse?
    let isError: Bool
    let key: IdempotencyKey?
    var problem: String?

    var payload: JSONValue {
        .object([
            "status": response.map { .number(Double($0.status)) } ?? .null,
            "key": key.map { .string($0.value) } ?? .null,
            "body": response?.body ?? .object(["message": .string(problem ?? "The tool call failed.")])
        ])
    }

    static func failure(_ message: String, key: IdempotencyKey? = nil) -> Self {
        Self(response: nil, isError: true, key: key, problem: message)
    }
}

/// Serializes the seat's HTTP calls, including the heartbeat and any
/// criterion start sent on behalf of a pass. Actor isolation alone would
/// let a heartbeat interleave while a tool call awaits the API.
actor ToolCaller {
    private let transport: @Sendable (ToolRequest) async throws -> ToolResponse
    private let now: @Sendable () -> Duration
    private var window = ActivityWindow()
    private var held = HeldWork()
    private var sending = false
    private let declarationKey = IdempotencyKey()
    private var hasDeclared = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    // Retrying an accepted report must still work after the last action
    // closes the task and clears the current lease.
    private var authorizedActionReports: [IdempotencyKey: [String: String]] = [:]
    // A lost reply can mean the start was stored. Use the same start key
    // when the client retries the pass with its separate key.
    private var unconfirmedStarts: [IdempotencyKey: ToolRequest] = [:]

    init(
        transport: @escaping @Sendable (ToolRequest) async throws -> ToolResponse,
        now: (@Sendable () -> Duration)? = nil
    ) {
        self.transport = transport
        let start = ContinuousClock.now
        self.now = now ?? { start.duration(to: .now) }
    }

    func recordActivity() {
        window.recordCall(at: now())
    }

    func call(_ tool: ToolDefinition, arguments: [String: JSONValue], capabilities: [SeatCapability]? = nil) async -> ToolResult {
        recordActivity()
        var request: ToolRequest
        do {
            request = try Self.request(for: tool, arguments: arguments)
        } catch let error as InvalidArgument {
            return .failure(error.message)
        } catch {
            return .failure("Invalid tool arguments.")
        }
        await waitForTurn()
        defer { finishTurn() }

        // Local initialization and tool discovery also work offline. Register
        // before the session's first authenticated call, before it can claim
        // any work. Keep the key across a lost reply.
        if let capabilities {
            let body: [String: JSONValue] = ["capabilities": .array(capabilities.map { .string($0.rawValue) })]
            if request.operation == .declareCapabilities {
                request.body = body
                let result = await send(request)
                hasDeclared = !result.isError && result.response?.body["outcome"]?.stringValue == "completed"
                return result
            }
            if !hasDeclared {
                let declaration = await send(ToolRequest(operation: .declareCapabilities, body: body, key: declarationKey))
                guard !declaration.isError, declaration.response?.body["outcome"]?.stringValue == "completed" else {
                    return ToolResult(response: declaration.response, isError: true, key: request.key,
                                      problem: "Could not register the session’s capabilities. Retry the tool call.")
                }
                hasDeclared = true
            }
        }
        let result = await perform(request, suppliedKey: arguments["idempotency_key"] != nil)
        if request.operation == .getJoin { observeJoin(result) }
        return result
    }

    /// What the seat's latest join instructions said that changes its tools
    /// (FR-210, FR-215, FR-208): whether the API's agent actions switch is on,
    /// the gated operations (`GatedAgentTools`) they named in
    /// `gated_operations`, whether they carry Manage agents limits, and
    /// whether they name the seat that added it. Off and empty until they
    /// say otherwise, so the tools stay as they were while every switch and
    /// gating setting is off. The session makes no call of its own to learn
    /// them: the agent reads its join instructions first.
    struct JoinFields: Equatable, Sendable {
        var gatedOperations: Set<String> = []
        var managing = false
        var added = false
    }

    private(set) var agentActionsEnabled = false
    private(set) var joinFields = JoinFields()
    private var toolListChanged = false

    /// The gated operations the latest join instructions named.
    var gatedOperations: Set<String> { joinFields.gatedOperations }

    /// True once after the join instructions change the tools, when the
    /// server sends one `notifications/tools/list_changed`.
    func takeToolListChange() -> Bool {
        defer { toolListChanged = false }
        return toolListChanged
    }

    private func observeJoin(_ result: ToolResult) {
        guard !result.isError, let body = result.response?.body else { return }
        let enabled = body["agent_actions_enabled"] == .bool(true)
        let fields = JoinFields(
            gatedOperations: Set((body["gated_operations"]?.arrayValue ?? []).compactMap(\.stringValue)),
            managing: (body["manage_agents"]?.objectValue).map { !$0.isEmpty } ?? false,
            added: body["added_by_seat_id"]?.stringValue != nil)
        if enabled != agentActionsEnabled || fields != joinFields {
            agentActionsEnabled = enabled
            joinFields = fields
            toolListChanged = true
        }
    }

    func heartbeat() async {
        await waitForTurn()
        defer { finishTurn() }
        guard !Task.isCancelled, window.isOpen(at: now()), let item = held.item else { return }
        _ = await send(item.heartbeat)
    }

    private func perform(_ request: ToolRequest, suppliedKey: Bool) async -> ToolResult {
        guard let key = request.key else { return await send(request) }

        if request.operation == .reportActionDone {
            if authorizedActionReports[key] == request.path { return await send(request) }
            guard let task = request.path["id"], let action = request.path["aid"],
                  held.hasStartedAction(task: task, action: action) else {
                return .failure("Call start_action before carrying out the action, then report it done.")
            }
        }
        if held.knows(key) { return await send(request) }

        if let attempt = unconfirmedStarts[key],
           request.operation != .passCriterion || attempt.path != request.path {
            return .failure("This key was already used for a different criterion pass.", key: key)
        }
        if suppliedKey, HeldWork.tracksCommand(request), unconfirmedStarts[key] == nil {
            // The client may have used this key before this process began.
            // A stored result must not reopen a criterion or move the lease.
            let lookup = await send(ToolRequest(operation: .getCommand, path: ["key": key.value]))
            switch lookup.response?.status {
            case 200:
                // A command observed while it was pending can still establish
                // this session's lease, even if it settles before this retry.
                if lookup.response?.body["outcome"]?.stringValue != OutcomeKind.pending.rawValue {
                    held.ignoreStoredOutcome(for: key)
                }
                return await send(request)
            case 404:
                break
            default:
                return ToolResult(response: lookup.response, isError: true, key: key,
                                  problem: "Could not check the command key. Retry with the same key.")
            }
        }

        if request.operation == .passCriterion, let task = request.path["id"], let criterion = request.path["cid"],
           !held.hasStartedCriterion(task: task, criterion: criterion),
           let failure = await announceCriterion(for: request, passKey: key) {
            return failure
        }
        unconfirmedStarts.removeValue(forKey: key)
        if request.operation == .reportActionDone { authorizedActionReports[key] = request.path }
        return await send(request)
    }

    /// A failure to announce the criterion stops the pass. The client's
    /// key remains the key of the pass, never the synthesized start's key.
    private func announceCriterion(for request: ToolRequest, passKey: IdempotencyKey) async -> ToolResult? {
        let start = unconfirmedStarts[passKey] ??
            ToolRequest(operation: .startCriterion, path: request.path, key: IdempotencyKey())
        let result = await send(start)
        if result.response?.status == 200, !result.isError { return nil }

        if result.response == nil || result.response?.status == 202 || result.response?.isWorkspaceLocked == true {
            unconfirmedStarts[passKey] = start
        } else {
            unconfirmedStarts.removeValue(forKey: passKey)
        }
        let response = result.response.map { answer in
            // Preserve the refusal or transport status without presenting
            // the internal command's key as an alternative pass key.
            var body = answer.body
            if var fields = body.objectValue {
                fields.removeValue(forKey: "key")
                body = .object(fields)
            }
            return ToolResponse(status: answer.status, body: body)
        }
        return ToolResult(response: response, isError: true, key: passKey,
                          problem: "Could not confirm start_criterion. Retry the pass with the same key.")
    }

    private func send(_ request: ToolRequest) async -> ToolResult {
        do {
            let activityDeadline = window.deadline ?? now()
            let deadline = min(activityDeadline, held.deadline(for: request) ?? activityDeadline)
            var response = try await transport(request)
            while response.isWorkspaceLocked {
                let remaining = deadline - now()
                guard remaining > .zero else { break }
                try await Task.sleep(for: min(.seconds(1), remaining))
                guard now() < deadline else { break }
                response = try await transport(request)
            }
            held.observe(request, response: response, at: now())
            let refused = request.operation == .getCommand &&
                response.body["outcome"]?.stringValue == OutcomeKind.refused.rawValue
            let isError = !(200..<300).contains(response.status) || refused
            return ToolResult(response: response, isError: isError, key: request.key)
        } catch {
            // Network errors can contain headers, URLs or response content.
            let message = "Could not get an answer from the API."
            return .failure(request.key == nil ? message : message + " Retry with the same key.", key: request.key)
        }
    }

    private func waitForTurn() async {
        if sending {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            sending = true
        }
    }

    private func finishTurn() {
        if waiters.isEmpty {
            sending = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    private struct InvalidArgument: Error {
        let message: String
    }

    private static func request(for tool: ToolDefinition, arguments: [String: JSONValue]) throws -> ToolRequest {
        let operation = tool.operation
        var request = ToolRequest(operation: operation)
        var body = arguments

        for segment in operation.path.split(separator: "/") where segment.hasPrefix("{") && segment.hasSuffix("}") {
            let name = String(segment.dropFirst().dropLast())
            guard let argument = body.removeValue(forKey: name)?.stringValue else {
                throw InvalidArgument(message: "The tool needs the \(name) argument.")
            }
            if operation == .getCommand {
                guard IdempotencyKey(argument) != nil else {
                    throw InvalidArgument(message: "The key argument must be an idempotency key.")
                }
                request.path[name] = argument
            } else {
                guard let id = UUID(uuidString: argument) else {
                    throw InvalidArgument(message: "The \(name) argument must be a UUID.")
                }
                request.path[name] = id.contractString
            }
        }

        if operation.method == .post {
            if let value = body.removeValue(forKey: "idempotency_key") {
                guard let key = value.stringValue.flatMap(IdempotencyKey.init) else {
                    throw InvalidArgument(message: "The idempotency_key argument is invalid.")
                }
                request.key = key
            } else {
                request.key = IdempotencyKey()
            }
            request.body = body
        } else if operation == .getNext {
            if let value = body.removeValue(forKey: "wait") {
                guard let wait = value.intValue, (0...NextWait.maximum).contains(wait) else {
                    throw InvalidArgument(message: "The wait argument must be an integer from 0 to \(NextWait.maximum).")
                }
                request.wait = wait
            } else {
                request.wait = NextWait.defaultSeconds
            }
        }
        if operation.method == .get {
            let properties = tool.inputSchema["properties"]?.objectValue ?? [:]
            let required = tool.inputSchema["required"]?.arrayValue ?? []
            for name in properties.keys.sorted() where request.path[name] == nil && name != "wait" {
                guard let value = body.removeValue(forKey: name) else {
                    if required.contains(.string(name)) {
                        throw InvalidArgument(message: "The tool needs the \(name) argument.")
                    }
                    continue
                }
                guard let string = value.stringValue else {
                    throw InvalidArgument(message: "The \(name) argument must be a string.")
                }
                if properties[name]?["format"] == .string("uuid") {
                    guard let id = UUID(uuidString: string) else {
                        throw InvalidArgument(message: "The \(name) argument must be a UUID.")
                    }
                    request.query.append(URLQueryItem(name: name, value: id.contractString))
                } else {
                    request.query.append(URLQueryItem(name: name, value: string))
                }
            }
        }
        if operation.method == .get, !body.isEmpty {
            throw InvalidArgument(message: "The tool received an unexpected argument.")
        }
        return request
    }
}
