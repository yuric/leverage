import Foundation
import LeverageKit

enum GrokAgentStdio {
    enum Method: String, CaseIterable {
        case initialize = "initialize"
        case authInfo = "_x.ai/auth/info"
        case billing = "_x.ai/billing"
    }

    enum UsageOutcome: Equatable, Sendable {
        case response(Data)
        case signedOut
        case unavailable
    }

    struct AccountResult: Equatable, Sendable {
        let authInfo: Data?
        let billing: Data?
    }

    private static let maxLines = 512
    private static let maxStreamBytes = 1 << 20

    static func usage(_ account: ReaderAccount) async -> UsageOutcome {
        await withSession(account) { child in
            let initOutcome = try await initialize(child: child, deadline: account.deadline)
            switch initOutcome {
            case .signedOut:
                return .signedOut
            case .unavailable:
                return .unavailable
            case .authenticated:
                break
            }
            let replyLine = try await sendRequest(
                .billing, id: 2, params: .object([:]), child: child, deadline: account.deadline)
            return replyLine.map { .response($0) } ?? .unavailable
        } ?? .unavailable
    }

    static func accountFacts(_ account: ReaderAccount) async -> AccountResult? {
        await withSession(account) { child in
            guard try await initialize(child: child, deadline: account.deadline) == .authenticated else {
                return AccountResult(authInfo: nil, billing: nil)
            }
            let authLine = try await sendRequest(
                .authInfo, id: 2, params: .object([:]), child: child, deadline: account.deadline)
            let billingLine = try await sendRequest(
                .billing, id: 3, params: .object([:]), child: child, deadline: account.deadline)
            return AccountResult(
                authInfo: authLine.flatMap(resultData),
                billing: billingLine.flatMap(resultData))
        }
    }

    private enum InitState {
        case authenticated
        case signedOut
        case unavailable
    }

    private struct RPCRequest: Encodable {
        let jsonrpc = "2.0"
        let id: Int
        let method: String
        let params: JSONValue
    }

    private static func withSession<Response: Sendable>(
        _ account: ReaderAccount, run: (RunningSubprocess) async throws -> Response
    ) async -> Response? {
        let timeLeft = account.deadline - ContinuousClock.now
        guard !Task.isCancelled, timeLeft > .zero,
              account.entry.harness == .grok,
              let arguments = ProviderCatalog.loginUsage(for: .grok).arguments.value
        else { return nil }

        var environment = account.environment
        environment["BROWSER"] = "false"
        environment["GROK_DISABLE_AUTOUPDATER"] = "1"

        guard let child = try? Subprocess.startSession(.init(
            executable: account.tool.path,
            arguments: arguments,
            environment: environment,
            workingDirectory: account.workingDirectory.path,
            timeLimit: timeLeft,
            gracePeriod: .seconds(1),
            maximumOutputBytes: 4 << 20))
        else { return nil }

        return await withTaskCancellationHandler {
            do {
                let response = try await run(child)
                try Task.checkCancellation()
                guard ContinuousClock.now < account.deadline else { throw SessionFailure.timedOut }
                child.closeInput()
                let stop = Task {
                    try await Task.sleep(for: .milliseconds(250))
                    child.stop()
                }
                defer { stop.cancel() }
                let result = await child.wait()
                return !result.outputTruncated && !Task.isCancelled ? response : nil
            } catch {
                child.closeInput()
                child.stop()
                _ = await child.wait()
                return nil
            }
        } onCancel: {
            child.stop()
        }
    }

    private enum SessionFailure: Error {
        case timedOut
        case exceededLimit
    }

    private static func initialize(child: RunningSubprocess, deadline: ContinuousClock.Instant) async throws -> InitState {
        let params: JSONValue = .object([
            "protocolVersion": .number(1),
            "clientInfo": .object([
                "name": .string("leverage"),
                "version": .string(leverageMacVersion),
            ]),
        ])
        guard let line = try await sendRequest(.initialize, id: 1, params: params, child: child, deadline: deadline),
              let reply = try? JSONDecoder().decode([String: JSONValue].self, from: line)
        else { return .unavailable }

        if let error = reply["error"], error != .null {
            let code = error["code"]?.intValue
            let message = error["message"]?.stringValue ?? ""
            if code == -32000 || message.localizedCaseInsensitiveContains("authentication required") {
                return .signedOut
            }
            return .unavailable
        }
        guard let result = reply["result"]?.objectValue else { return .unavailable }
        return isAuthenticated(result) ? .authenticated : .signedOut
    }

    private static func isAuthenticated(_ result: [String: JSONValue]) -> Bool {
        if let meta = result["_meta"]?.objectValue, let metaMethod = meta["defaultAuthMethodId"] {
            return isValidAuthMethodID(metaMethod)
        }
        if let method = result["defaultAuthMethodId"], isValidAuthMethodID(method) {
            return true
        }
        if let methods = result["authMethods"]?.arrayValue {
            for entry in methods {
                if entry["active"] == .bool(true)
                    || entry["isActive"] == .bool(true)
                    || entry["authenticated"] == .bool(true)
                    || entry["status"]?.stringValue == "active" {
                    return true
                }
            }
        }
        return false
    }

    private static func isValidAuthMethodID(_ value: JSONValue) -> Bool {
        guard let raw = value.stringValue else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lowered = trimmed.lowercased()
        return lowered != "none" && lowered != "null"
    }

    private static func sendRequest(
        _ method: Method, id: Int, params: JSONValue, child: RunningSubprocess, deadline: ContinuousClock.Instant
    ) async throws -> Data? {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw SessionFailure.timedOut }
        let lineData = try JSONEncoder().encode(RPCRequest(id: id, method: method.rawValue, params: params))
        try await child.writeLine(lineData)

        var lineCount = 0
        var totalBytes = 0
        while lineCount < maxLines, let line = await child.readLine() {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw SessionFailure.timedOut }
            lineCount += 1
            totalBytes += line.count
            guard totalBytes <= maxStreamBytes else { throw SessionFailure.exceededLimit }
            if line.isEmpty { continue }
            guard let object = try? JSONDecoder().decode([String: JSONValue].self, from: line) else {
                continue
            }
            guard object["method"] == nil, object["id"] == .number(Double(id)) else { continue }
            return line
        }
        return nil
    }

    private static func resultData(from rpcLine: Data) -> Data? {
        guard let reply = try? JSONDecoder().decode([String: JSONValue].self, from: rpcLine),
              reply["error"] == nil || reply["error"] == .null,
              let result = reply["result"], result.objectValue != nil
        else { return nil }
        return try? JSONEncoder().encode(result)
    }
}
