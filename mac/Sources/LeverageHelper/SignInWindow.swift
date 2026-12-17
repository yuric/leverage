#if os(macOS)
import AppKit
#endif
import Foundation
import LeverageKit

/// Opens the provider's own sign-in and goes on by itself once the account
/// is signed in, with no Retry (L604, L716, PV-4, CL-19).
///
/// Antigravity uses direct login when its help lists the required flag.
/// For older versions using ACP stdio sign-in, the helper
/// speaks JSON-RPC 2.0 `initialize` and `authenticate` over standard I/O so
/// the tool runs its own localhost OAuth callback server and opens the
/// browser itself, automatically trying `"oauth-business"` when
/// `"oauth-personal"` is rejected for personal-plan restrictions (never
/// logging JSON-RPC payloads or error messages, CL-29). For tools whose
/// sign-in reads an authorization code from standard input
/// (`readsFromTerminal == .yes`), the helper opens the verified OAuth URL
/// (unless the tool already opens the browser in production), waits for the
/// owner's pasted code over the local channel, and writes it once. For all
/// other providers, the helper runs the sign-in command with standard input
/// closed at EOF and polls status until it says signed in.
struct SignInWindow: Sendable {
    typealias OpenURL = @Sendable (URL) async -> Bool

    let locator: ToolLocator
    let timings: HelperTimings
    let pendingCodes: PendingSignInCodes
    let log: Log?
    let openURL: OpenURL
    private let hasCustomOpenURL: Bool

    init(
        locator: ToolLocator,
        timings: HelperTimings,
        pendingCodes: PendingSignInCodes = PendingSignInCodes(),
        log: Log? = nil,
        openURL: OpenURL? = nil
    ) {
        self.locator = locator
        self.timings = timings
        self.pendingCodes = pendingCodes
        self.log = log
        self.hasCustomOpenURL = openURL != nil
        self.openURL = openURL ?? Self.defaultOpenURL(
            toolDir: locator.settings.toolDir, environment: locator.settings.environment)
    }

    /// Convenience wrapper when only a boolean sign-in check is needed.
    func waitForSignIn(
        _ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?,
        credentialID: UUID? = nil,
        look: @Sendable @escaping () async -> Bool
    ) async -> Bool {
        await waitForSignIn(
            entry, tool: tool, accountFolder: accountFolder, credentialID: credentialID,
            probe: { SignInProbeResult(signedIn: await look()) })
    }

    /// True once `probe` says signed in; false when the wait ends first or
    /// the task is cancelled. The sign-in child is reaped before returning,
    /// so the caller can remove its account folder.
    func waitForSignIn(
        _ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?,
        credentialID: UUID? = nil,
        probe: @Sendable () async -> SignInProbeResult
    ) async -> Bool {
        let signIn = entry.signIn.value
        let deadline = ContinuousClock.now + timings.waitAtMost
        var useACP = signIn.usesACP
        if signIn.acpFallbackArguments != nil {
            guard let supported = await supportsDirectLogin(entry, tool: tool, accountFolder: accountFolder),
                  !Task.isCancelled else {
                if let credentialID { await pendingCodes.discard(credentialID: credentialID) }
                return false
            }
            useACP = !supported
        }
        if useACP {
            let result = await runACPAuthLoop(
                entry, tool: tool, accountFolder: accountFolder, deadline: deadline, probe: probe)
            // Both modes share the app's waiting state. Never carry a code
            // pasted during browser-only sign-in into a subsequent login.
            if let credentialID { await pendingCodes.discard(credentialID: credentialID) }
            return result
        }
        if signIn.readsFromTerminal == .yes {
            guard let credentialID else { return false }
            let result = await runTerminalCodeLoop(
                entry, tool: tool, accountFolder: accountFolder, credentialID: credentialID,
                deadline: deadline, look: { await probe().signedIn })
            await pendingCodes.discard(credentialID: credentialID)
            return result
        }
        var window: RunningSubprocess?
        if let arguments = entry.signIn.value.arguments {
            window = try? Subprocess.start(SubprocessRequest(
                executable: tool.path, arguments: arguments,
                environment: locator.signInEnvironment(entry, toolPath: tool.path, accountFolder: accountFolder),
                timeLimit: timings.waitAtMost, gracePeriod: .seconds(2), maximumOutputBytes: 64 << 10))
        }

        let every: Duration
        if case .testPrompt = entry.status.value.reading {
            every = timings.promptEvery
        } else {
            every = timings.lookEvery
        }
        let signedIn = await Waiting.until(every: every, atMost: timings.waitAtMost) { await probe().signedIn }
        if let window {
            window.stop()
            _ = await window.wait()
        }
        return signedIn
    }

    /// Probe only the installed command, in the same account environment.
    /// Older tools can reject the unknown subcommand. A cancelled or timed-out
    /// probe must never start a second process.
    private func supportsDirectLogin(
        _ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?
    ) async -> Bool? {
        guard !Task.isCancelled, let arguments = entry.signIn.value.arguments,
              let flag = arguments.last, flag.hasPrefix("--") else { return nil }
        let request = SubprocessRequest(
            executable: tool.path, arguments: arguments.dropLast() + ["--help"],
            environment: locator.signInEnvironment(entry, toolPath: tool.path, accountFolder: accountFolder),
            timeLimit: min(timings.commandLimit, timings.waitAtMost), gracePeriod: .seconds(2),
            maximumOutputBytes: 64 << 10)
        guard let result = try? await Subprocess.run(request), result.endedBy == nil,
              case .exited = result.termination, !result.outputTruncated else { return nil }
        return result.succeeded && [result.standardOutput, result.standardError].contains { output in
            Self.stripANSI(String(decoding: output, as: UTF8.self))
                .split(whereSeparator: \.isWhitespace).contains(Substring(flag))
        }
    }

    // MARK: ACP JSON-RPC 2.0 loopback sign-in

    private struct ACPRequest<Params: Encodable>: Encodable {
        let jsonrpc = "2.0"
        let id: Int
        let method: String
        let params: Params
    }

    private struct ACPInitializeParams: Encodable {
        let protocolVersion: Int
    }

    private struct ACPAuthenticateParams: Encodable {
        let methodId: String
    }

    private enum ACPMethodOutcome {
        case authenticated
        case tryBusinessFallback
        case failed
    }

    private func runACPAuthLoop(
        _ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?,
        deadline: ContinuousClock.Instant, probe: @Sendable () async -> SignInProbeResult
    ) async -> Bool {
        let signIn = entry.signIn.value
        guard let arguments = signIn.acpFallbackArguments ?? signIn.arguments, !arguments.isEmpty else { return false }
        let methods = signIn.acpAuthMethods
        guard !methods.isEmpty else { return false }

        let clock = ContinuousClock()

        for (index, methodId) in methods.enumerated() {
            let remaining = deadline - clock.now
            guard !Task.isCancelled, remaining > .zero else { return false }
            let hasBusinessFallback = methods[(index + 1)...].contains("oauth-business")

            let request = SubprocessRequest(
                executable: tool.path,
                arguments: arguments,
                environment: locator.signInEnvironment(entry, toolPath: tool.path, accountFolder: accountFolder),
                timeLimit: remaining,
                gracePeriod: .seconds(2),
                maximumOutputBytes: 64 << 10)
            guard let child = try? Subprocess.startSession(request) else { return false }

            let outcome = await withTaskCancellationHandler {
                await Self.authenticateViaACP(
                    child: child, methodId: methodId, canFallbackToBusiness: hasBusinessFallback)
            } onCancel: {
                child.stop()
            }

            guard !Task.isCancelled else { return false }
            switch outcome {
            case .failed:
                return false
            case .tryBusinessFallback:
                guard hasBusinessFallback else { return false }
                continue
            case .authenticated:
                let probed = await probe()
                if probed.signedIn {
                    return true
                }
                if probed.personalPlansDisallowed, hasBusinessFallback {
                    continue
                }
                return false
            }
        }
        return false
    }

    private static func authenticateViaACP(
        child: RunningSubprocess, methodId: String, canFallbackToBusiness: Bool
    ) async -> ACPMethodOutcome {
        @Sendable func shutdownAndWait(forceStop: Bool) async -> SubprocessResult {
            child.closeInput()
            if forceStop { child.stop() }
            let watchdog = Task {
                try await Task.sleep(for: .seconds(5))
                child.stop()
            }
            defer { watchdog.cancel() }
            return await child.wait()
        }

        do {
            let initWritten = try await writeJSONLine(
                ACPRequest(id: 1, method: "initialize", params: ACPInitializeParams(protocolVersion: 1)),
                to: child)
            guard initWritten,
                  let initReply = await readACPResponse(id: 1, from: child),
                  !Task.isCancelled,
                  initReply["error"] == nil || initReply["error"] == .null,
                  let initResult = initReply["result"],
                  initResult.objectValue != nil
            else {
                _ = await shutdownAndWait(forceStop: true)
                return .failed
            }

            if let methods = initResult["authMethods"]?.arrayValue {
                let advertised = methods.compactMap { $0["id"]?.stringValue ?? $0.stringValue }
                if !advertised.contains(methodId) {
                    _ = await shutdownAndWait(forceStop: true)
                    if methodId == "oauth-personal", canFallbackToBusiness,
                       advertised.contains("oauth-business") {
                        return .tryBusinessFallback
                    }
                    return .failed
                }
            }

            let authWritten = try await writeJSONLine(
                ACPRequest(id: 2, method: "authenticate", params: ACPAuthenticateParams(methodId: methodId)),
                to: child)
            guard authWritten,
                  let authReply = await readACPResponse(id: 2, from: child),
                  !Task.isCancelled
            else {
                _ = await shutdownAndWait(forceStop: true)
                return .failed
            }

            if let errorValue = authReply["error"], errorValue != .null {
                _ = await shutdownAndWait(forceStop: true)
                if methodId == "oauth-personal", canFallbackToBusiness,
                   shouldFallbackToBusiness(fromACPError: errorValue) {
                    return .tryBusinessFallback
                }
                return .failed
            }

            guard let authResult = authReply["result"], authResult != .null else {
                _ = await shutdownAndWait(forceStop: true)
                return .failed
            }

            _ = await shutdownAndWait(forceStop: false)
            guard !Task.isCancelled else {
                return .failed
            }
            return .authenticated
        } catch {
            _ = await shutdownAndWait(forceStop: true)
            return .failed
        }
    }

    private static func writeJSONLine<T: Encodable>(_ payload: T, to child: RunningSubprocess) async throws -> Bool {
        guard !Task.isCancelled else { return false }
        let data = try JSONEncoder().encode(payload)
        try await child.writeLine(data)
        return true
    }

    private static func readACPResponse(id: Int, from child: RunningSubprocess) async -> [String: JSONValue]? {
        let maxLines = 128
        for _ in 0..<maxLines {
            guard !Task.isCancelled, let lineData = await child.readLine() else { return nil }
            if lineData.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) {
                continue
            }
            guard let message = try? JSONDecoder().decode([String: JSONValue].self, from: lineData) else {
                return nil
            }
            // Skip JSON-RPC notifications (no id) and unsolicited server requests (have method).
            guard message["method"] == nil, message["id"]?.intValue == id else {
                continue
            }
            return message
        }
        return nil
    }

    private static func shouldFallbackToBusiness(fromACPError errorValue: JSONValue) -> Bool {
        let rawMessage = errorValue["message"]?.stringValue ?? errorValue.stringValue ?? ""
        let message = rawMessage.lowercased()
        guard !message.contains("doesn't have access"),
              !message.contains("does not have access"),
              !message.contains("no license") else {
            return false
        }
        return SignInProbeResult.personalPlansDisallowed(in: rawMessage)
            || message.contains("oauth-business")
            || message.contains("enterprise")
            || message.contains("use business")
            || message.contains("business auth")
    }

    private func runTerminalCodeLoop(
        _ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?, credentialID: UUID,
        deadline: ContinuousClock.Instant, look: @Sendable () async -> Bool
    ) async -> Bool {
        guard let arguments = entry.signIn.value.arguments else { return false }
        let clock = ContinuousClock()
        let maxAttempts = 5

        for _ in 0..<maxAttempts {
            let remaining = deadline - clock.now
            guard !Task.isCancelled, remaining > .zero else { return false }

            let request = SubprocessRequest(
                executable: tool.path,
                arguments: arguments,
                environment: locator.signInEnvironment(entry, toolPath: tool.path, accountFolder: accountFolder),
                timeLimit: remaining,
                gracePeriod: .seconds(2),
                maximumOutputBytes: 64 << 10)
            guard let child = try? Subprocess.startSession(request) else { return false }

            let url = await withTaskCancellationHandler {
                await Self.readAuthorizationURL(from: child, allowing: entry.signIn.value)
            } onCancel: {
                child.stop()
            }
            guard !Task.isCancelled, let url else {
                if !Task.isCancelled { log?.warning("sign-in command offered no allowed authorization link") }
                child.stop()
                _ = await child.wait()
                return false
            }
            if shouldOpenExtractedURL(for: entry) {
                guard await openURL(url) else {
                    log?.warning("could not open browser for sign-in")
                    child.stop()
                    _ = await child.wait()
                    return false
                }
            }

            let codeDeadline = deadline - clock.now
            guard !Task.isCancelled, codeDeadline > .zero,
                  let code = await pendingCodes.take(credentialID: credentialID, atMost: codeDeadline) else {
                child.stop()
                _ = await child.wait()
                return false
            }

            let sent = await Self.sendCode(code, to: child)
            guard !Task.isCancelled, sent else {
                child.stop()
                _ = await child.wait()
                return false
            }
            let exitResult = await withTaskCancellationHandler {
                await child.wait()
            } onCancel: {
                child.stop()
            }
            guard !Task.isCancelled else { return false }
            if exitResult.succeeded {
                return await look()
            }
        }
        return false
    }

    private static func sendCode(_ code: SignInCode, to child: RunningSubprocess) async -> Bool {
        var bytes = code.takeData()
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        guard !bytes.isEmpty else { return false }
        do {
            try await child.writeLine(bytes)
            child.closeInput()
            return true
        } catch {
            return false
        }
    }

    private static func readAuthorizationURL(
        from child: RunningSubprocess, allowing signIn: SignIn
    ) async -> URL? {
        for _ in 0..<64 {
            guard !Task.isCancelled, let lineData = await child.readLine() else { return nil }
            let line = String(decoding: lineData, as: UTF8.self)
            if let url = extractSignInURL(from: line, allowing: signIn) {
                return url
            }
            // The tool can already be waiting for a code after printing a
            // link. Reject an untrusted link without waiting for another line.
            if line.contains("://") { return nil }
        }
        return nil
    }

    static func extractSignInURL(from line: String, allowing signIn: SignIn) -> URL? {
        let cleaned = stripANSI(line)
        for token in cleaned.split(whereSeparator: \.isWhitespace) {
            var candidate = String(token)
            while let last = candidate.last, ".,)]>\"'".contains(last) {
                candidate.removeLast()
            }
            guard candidate.lowercased().hasPrefix("https://"),
                  let url = URL(string: candidate, encodingInvalidCharacters: false),
                  signIn.permits(url) else { continue }
            return url
        }
        return nil
    }

    static func stripANSI(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var out = ""
        out.reserveCapacity(scalars.count)
        var index = 0
        while index < scalars.count {
            if scalars[index].value == 0x1B, index + 1 < scalars.count {
                let next = scalars[index + 1].value
                if next == 0x5B {
                    var scan = index + 2
                    while scan < scalars.count, (0x20...0x3F).contains(scalars[scan].value) {
                        scan += 1
                    }
                    if scan < scalars.count, (0x40...0x7E).contains(scalars[scan].value) {
                        scan += 1
                    }
                    index = scan
                    continue
                }
                if next == 0x5D {
                    var scan = index + 2
                    while scan < scalars.count {
                        if scalars[scan].value == 0x07 {
                            scan += 1
                            break
                        }
                        if scalars[scan].value == 0x1B,
                           scan + 1 < scalars.count,
                           scalars[scan + 1].value == 0x5C {
                            scan += 2
                            break
                        }
                        scan += 1
                    }
                    index = scan
                    continue
                }
            }
            out.unicodeScalars.append(scalars[index])
            index += 1
        }
        return out
    }

    private func shouldOpenExtractedURL(for entry: ProviderEntry) -> Bool {
        if hasCustomOpenURL { return true }
        if (locator.settings.toolDir ?? "").isEmpty, entry.signIn.value.opensBrowserItself == .yes {
            return false
        }
        return true
    }

    private static func defaultOpenURL(toolDir: String?, environment: [String: String]) -> OpenURL {
        { url in
            guard url.absoluteString.hasPrefix("https://") else { return false }
            if let toolDir, !toolDir.isEmpty {
                let standInOpen = URL(fileURLWithPath: toolDir).appendingPathComponent("open").path
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: standInOpen, isDirectory: &isDir),
                      !isDir.boolValue,
                      FileManager.default.isExecutableFile(atPath: standInOpen) else {
                    return true
                }
                let result = try? await Subprocess.run(SubprocessRequest(
                    executable: standInOpen,
                    arguments: [],
                    environment: Subprocess.environment(
                        allowing: [EnvironmentKeys.home, EnvironmentKeys.tmpdir, EnvironmentKeys.lang,
                                   EnvironmentKeys.user],
                        from: environment,
                        setting: [EnvironmentKeys.path: "\(toolDir):/usr/bin:/bin"]),
                    timeLimit: .seconds(10),
                    gracePeriod: .seconds(2),
                    maximumOutputBytes: 16 << 10))
                return result?.succeeded == true
            }
            #if os(macOS)
            // Keep the OAuth URL out of process arguments.
            return await MainActor.run { NSWorkspace.shared.open(url) }
            #else
            return false
            #endif
        }
    }
}

/// Looking again and again until something holds (CL-19).
enum Waiting {
    /// Looks at once and then every `every`, until `look` is true (true),
    /// or `atMost` has passed or the task is cancelled (false).
    static func until(every: Duration, atMost: Duration, _ look: @Sendable () async -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + atMost
        while !Task.isCancelled {
            if await look() { return true }
            let next = clock.now + every
            guard next < deadline else { break }
            try? await Task.sleep(until: next, clock: clock)
        }
        return false
    }
}
