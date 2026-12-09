import Foundation
import LeverageKit

struct GeminiUsageReader: UsageReader {
    func read(_ account: ReaderAccount) async throws -> UsageReading {
        try Task.checkCancellation()
        let timeLeft = account.deadline - ContinuousClock.now
        guard timeLeft > .zero,
              account.entry.harness == .agy,
              let arguments = ProviderCatalog.loginUsage(for: .agy).arguments.value
        else { return UsageReading(state: .unavailable) }

        var environment = account.environment
        environment["BROWSER"] = "false"

        let result = try await Subprocess.run(SubprocessRequest(
            executable: account.tool.path,
            arguments: arguments,
            environment: environment,
            workingDirectory: account.workingDirectory.path,
            timeLimit: timeLeft,
            gracePeriod: .seconds(1),
            maximumOutputBytes: 1 << 20))
        guard !result.outputTruncated, !Task.isCancelled, result.endedBy == nil else {
            return UsageReading(state: .unavailable)
        }

        let stderrText = String(decoding: result.standardError, as: UTF8.self)
        guard result.succeeded else {
            let stdoutText = String(decoding: result.standardOutput, as: UTF8.self)
            if GeminiUsageParser.isSignedOutText(stdoutText) || GeminiUsageParser.isSignedOutText(stderrText) {
                return UsageReading(state: .signedOut)
            }
            return UsageReading(state: .unavailable)
        }

        let reading = GeminiUsageParser.parse(result.standardOutput)
        if reading.state == .unavailable, GeminiUsageParser.isSignedOutText(stderrText) {
            return UsageReading(state: .signedOut)
        }
        return reading
    }
}
