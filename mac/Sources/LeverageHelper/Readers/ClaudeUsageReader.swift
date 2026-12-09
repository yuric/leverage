import Foundation
import LeverageKit

struct ClaudeUsageReader: UsageReader {
    private static let maxLines = 512
    private static let maxStreamBytes = 1 << 20
    private static let requestLine = Data(
        #"{"type":"control_request","request_id":"u1","request":{"subtype":"get_usage","skip_behaviors":true,"detached":true}}"#
            .utf8)

    var now: @Sendable () -> Date = { Date() }

    func read(_ account: ReaderAccount) async throws -> UsageReading {
        try Task.checkCancellation()
        let timeLeft = account.deadline - ContinuousClock.now
        guard timeLeft > .zero,
              let folder = account.accountFolder,
              account.environment["CLAUDE_CONFIG_DIR"] == folder.path,
              account.entry.harness == .claudeCode,
              let arguments = ProviderCatalog.loginUsage(for: .claudeCode).arguments.value,
              let child = try? Subprocess.startSession(SubprocessRequest(
                  executable: account.tool.path,
                  arguments: arguments,
                  environment: account.environment,
                  workingDirectory: account.workingDirectory.path,
                  timeLimit: timeLeft,
                  gracePeriod: .seconds(1),
                  maximumOutputBytes: 4 << 20))
        else { return UsageReading(state: .unavailable) }

        return await withTaskCancellationHandler {
            do {
                do {
                    try await child.writeLine(Self.requestLine)
                } catch {
                    if error is CancellationError || Task.isCancelled || ContinuousClock.now >= account.deadline {
                        throw error
                    }
                    // The child may have exited immediately with an auth error before reading stdin.
                    child.closeInput()
                }
                var matchedLine: Data?
                var fallbackLines: [Data] = []
                var lineCount = 0
                var totalBytes = 0

                while lineCount < Self.maxLines, let line = await child.readLine() {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < account.deadline else { throw Failure.timedOut }
                    lineCount += 1
                    totalBytes += line.count
                    guard totalBytes <= Self.maxStreamBytes else { throw Failure.exceededLimit }
                    if line.isEmpty { continue }
                    if isTargetControlResponse(line) {
                        matchedLine = line
                        break
                    }
                    fallbackLines.append(line)
                }

                try Task.checkCancellation()
                guard ContinuousClock.now < account.deadline else { throw Failure.timedOut }
                child.closeInput()
                let stop = Task {
                    try await Task.sleep(for: .milliseconds(250))
                    child.stop()
                }
                defer { stop.cancel() }
                let result = await child.wait()
                guard !result.outputTruncated, !Task.isCancelled else {
                    return UsageReading(state: .unavailable)
                }

                guard let matchedLine else {
                    let combined = fallbackLines.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
                        + "\n" + String(decoding: result.standardError, as: UTF8.self)
                    return UsageReading(state: ClaudeUsageParser.isSignedOutText(combined) ? .signedOut : .unavailable)
                }

                var reading = ClaudeUsageParser.parse(matchedLine)
                if reading.state == .ok, reading.resets == nil {
                    reading.resets = ClaudeResetCache.read(accountFolder: folder, now: now())
                }
                return reading
            } catch {
                child.closeInput()
                child.stop()
                _ = await child.wait()
                return UsageReading(state: .unavailable)
            }
        } onCancel: {
            child.stop()
        }
    }

    private enum Failure: Error {
        case timedOut
        case exceededLimit
    }

    private func isTargetControlResponse(_ line: Data) -> Bool {
        guard let object = try? JSONDecoder().decode([String: JSONValue].self, from: line),
              object["type"]?.stringValue == "control_response",
              let response = object["response"]?.objectValue,
              response["request_id"]?.stringValue == "u1"
        else { return false }
        return true
    }
}
