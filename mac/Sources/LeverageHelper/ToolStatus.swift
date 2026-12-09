import Foundation
import LeverageKit

/// Outcome of checking sign-in readiness (`PV-3`). Only booleans leave the
/// status probe: raw output and eligibility messages stay out of logs and
/// server progress reports (`IN-25`, `CL-29`).
struct SignInProbeResult: Equatable, Sendable {
    let signedIn: Bool
    let personalPlansDisallowed: Bool

    init(signedIn: Bool, personalPlansDisallowed: Bool = false) {
        self.signedIn = signedIn
        self.personalPlansDisallowed = personalPlansDisallowed
    }

    static func personalPlansDisallowed(in detail: String?) -> Bool {
        guard let detail else { return false }
        return detail.localizedCaseInsensitiveContains("personal plans are not allowed")
    }
}

/// Is this account signed in (PV-3). The status command is LeverageKit's
/// `SignInStatus`, the one copy the runner uses too (plan §2.2, AR-002);
/// its output is never stored, logged or sent (IN-25). Where the provider
/// has no status command (Antigravity), the answering check, a test
/// prompt, is the sign-in check.
struct ToolStatus: Sendable {
    let locator: ToolLocator
    let prober: any TestPrompting
    let settings: HelperSettings

    func checkSignIn(_ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?) async -> SignInProbeResult {
        let answer = await SignInStatus.check(
            entry, toolPath: tool.path,
            environment: locator.toolEnvironment(entry, toolPath: tool.path, accountFolder: accountFolder),
            timeLimit: locator.timings.commandLimit)
        switch answer {
        case .signedIn: return SignInProbeResult(signedIn: true)
        case .signedOut, .couldNotTell: return SignInProbeResult(signedIn: false)
        case .noStatusCommand:
            let outcome = await prober.probe(entry, tool: tool, accountFolder: accountFolder, settings: settings)
            return SignInProbeResult(
                signedIn: outcome.answered,
                personalPlansDisallowed: !outcome.answered
                    && SignInProbeResult.personalPlansDisallowed(in: outcome.detail))
        }
    }

    func isSignedIn(_ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?) async -> Bool {
        await checkSignIn(entry, tool: tool, accountFolder: accountFolder).signedIn
    }
}
