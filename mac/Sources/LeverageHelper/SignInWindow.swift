import Foundation
import LeverageKit

/// Opens the provider's own sign-in and goes on by itself once the account
/// is signed in, with no Retry (L604, L716, PV-4, CL-19).
///
/// For most providers, the helper runs the sign-in command with standard input
/// closed at EOF and polls status until it says signed in. For a tool whose
/// sign-in reads an authorization code from standard input (Antigravity,
/// `readsFromTerminal == .yes`), the helper starts one interactive session,
/// validates and opens the printed OAuth URL in the browser, waits for the
/// owner's pasted code over the local channel, and writes it once (never
/// logging URLs or pasted codes and zeroing code bytes immediately).
struct SignInWindow: Sendable {
    typealias OpenURL = @Sendable (URL) async -> Bool

    let locator: ToolLocator
    let timings: HelperTimings
    let pendingCodes: PendingSignInCodes
    let log: Log?
    let openURL: OpenURL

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
        self.openURL = openURL ?? Self.defaultOpenURL(
            toolDir: locator.settings.toolDir, environment: locator.settings.environment)
    }

    /// True once `look` says signed in; false when the wait ends first or
    /// the task is cancelled. The sign-in child is reaped before returning,
    /// so the caller can remove its account folder.
    func waitForSignIn(
        _ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?,
        credentialID: UUID? = nil,
        look: @Sendable () async -> Bool
    ) async -> Bool {
        if entry.signIn.value.readsFromTerminal == .yes {
            return await waitForTerminalCode(
                entry, tool: tool, accountFolder: accountFolder, credentialID: credentialID, look: look)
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
        let signedIn = await Waiting.until(every: every, atMost: timings.waitAtMost, look)
        if let window {
            window.stop()
            _ = await window.wait()
        }
        return signedIn
    }

    private func waitForTerminalCode(
        _ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?, credentialID: UUID?,
        look: @Sendable () async -> Bool
    ) async -> Bool {
        guard let credentialID else { return false }
        let result = await runTerminalCodeLoop(
            entry, tool: tool, accountFolder: accountFolder, credentialID: credentialID, look: look)
        await pendingCodes.discard(credentialID: credentialID)
        return result
    }

    private func runTerminalCodeLoop(
        _ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?, credentialID: UUID,
        look: @Sendable () async -> Bool
    ) async -> Bool {
        guard let arguments = entry.signIn.value.arguments else { return false }
        let clock = ContinuousClock()
        let deadline = clock.now + timings.waitAtMost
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

            let url = await Self.readAuthorizationURL(from: child, allowing: entry.signIn.value)
            guard let url else {
                log?.warning("sign-in command offered no allowed authorization link")
                child.stop()
                _ = await child.wait()
                return false
            }
            guard await openURL(url) else {
                log?.warning("could not open browser for sign-in")
                child.stop()
                _ = await child.wait()
                return false
            }

            let codeDeadline = deadline - clock.now
            guard !Task.isCancelled, codeDeadline > .zero,
                  let code = await pendingCodes.take(credentialID: credentialID, atMost: codeDeadline) else {
                child.stop()
                _ = await child.wait()
                return false
            }

            let sent = await Self.sendCode(code, to: child)
            guard sent else {
                child.stop()
                _ = await child.wait()
                return false
            }
            let exitResult = await child.wait()
            if Task.isCancelled { return false }
            if exitResult.succeeded, await look() {
                return true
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
            let lower = candidate.lowercased()
            guard lower.hasPrefix("https://") || lower.hasPrefix("http://"),
                  let url = URL(string: candidate) else { continue }
            if signIn.permits(url) { return url }
        }
        return nil
    }

    private static func stripANSI(_ text: String) -> String {
        var out = ""
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "\u{1B}" {
                let next = text.index(after: index)
                if next < text.endIndex, text[next] == "[" {
                    var scan = text.index(after: next)
                    while scan < text.endIndex, !text[scan].isLetter {
                        scan = text.index(after: scan)
                    }
                    if scan < text.endIndex { scan = text.index(after: scan) }
                    index = scan
                    continue
                }
            }
            out.append(text[index])
            index = text.index(after: index)
        }
        return out
    }

    private static func defaultOpenURL(toolDir: String?, environment: [String: String]) -> OpenURL {
        { url in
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
                    arguments: [url.absoluteString],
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
            let result = try? await Subprocess.run(SubprocessRequest(
                executable: "/usr/bin/open",
                arguments: [url.absoluteString],
                environment: Subprocess.environment(
                    allowing: [EnvironmentKeys.home, EnvironmentKeys.tmpdir, EnvironmentKeys.lang,
                               EnvironmentKeys.user],
                    from: environment,
                    setting: [EnvironmentKeys.path: "/usr/bin:/bin"]),
                timeLimit: .seconds(10),
                gracePeriod: .seconds(2),
                maximumOutputBytes: 16 << 10))
            return result?.succeeded == true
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
