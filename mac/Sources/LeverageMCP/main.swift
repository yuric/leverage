import Foundation
import LeverageKit

if CommandLine.arguments.dropFirst() == ["--version"] {
    print("LeverageMCP \(leverageMacVersion)")
    exit(0)
}

let log = Log(component: "mcp")
// Before any call: what an earlier version's URL cache kept of this
// program's calls, a seat's token included.
LeftoverURLCache.remove()
do {
    let configuration = try MCPConfiguration(environment: ProcessInfo.processInfo.environment)
    let transport = HTTPTransport(baseURL: configuration.apiBaseURL, token: configuration.seatToken)
    let http = MCPHTTPClient(transport: transport)
    // One try, so that an API out of reach never holds up the tool list;
    // a gated tool is then left out, as while its setting is off.
    let joinOnce = AgentClient(transport: transport.retryingTransientRequests(.none))
    let server = MCPServer(
        input: .standardInput, output: .standardOutput,
        caller: ToolCaller(transport: http.send), catalog: ToolCatalog(role: configuration.role),
        log: log, token: configuration.seatToken, role: configuration.role,
        gatedOperations: {
            Set((try? await joinOnce.join(connection: .mcp))?.gatedOperations ?? [])
        }
    )
    try await server.run()
} catch let error as MCPConfiguration.Invalid {
    log.error(error.description)
    exit(2)
} catch {
    log.error("The MCP session ended after a stream error.")
    exit(1)
}
