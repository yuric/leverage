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

    static let personalPlanDisallowedPhrases = [
        "personal plans are not allowed",
        "personal plans are disabled by administrator policy",
        "consumer account sign-in is disabled by administrator policy",
        "personal plans are not available for enterprise sso sign-in",
        "an enterprise license is required by administrator policy",
        "stored plan is not permitted by administrator policy",
    ]

    static func personalPlansDisallowed(in detail: String?) -> Bool {
        guard let detail else { return false }
        let lower = detail.lowercased()
        return personalPlanDisallowedPhrases.contains { lower.contains($0) }
    }
}

/// Is this account signed in (PV-3). The status command is LeverageKit's
/// `SignInStatus`, the one copy the runner uses too (plan §2.2, AR-002);
/// its output is never stored, logged or sent (IN-25). Where the provider
/// has no status command common to all supported versions (Antigravity),
/// a test prompt checks readiness.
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
