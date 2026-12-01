import LeverageKit

enum AddTokenCopy: OwnerFacingCopy {
    case loginProviders, tokenProviders, stepName, nameLabel, tokenLabel, add
    // The model a token runs and its per-run spend ceiling (FR-077, FR-082).
    case modelLabel, modelPrice, ceilingLabel, ceilingHint, ceilingInvalid
    case nameContainsToken, checkWorks
    case helperNotRunning
    case failRejected, failUnreachable, failTimedOut, failMissing, failStore, failProvider, failAnswer

    var text: String {
        switch self {
        case .loginProviders: "Logins"
        case .tokenProviders: "API tokens"
        case .stepName: "Step 2 of 2. Name it and paste the token."
        case .nameLabel: "Name for this {provider} token"
        case .tokenLabel: "API token"
        case .add: "Add"
        case .modelLabel: "Model it runs"
        case .modelPrice: "{model} · {input} in, {output} out per million tokens"
        case .ceilingLabel: "Spend ceiling per run, in US dollars"
        case .ceilingHint: "A run stops when it has spent this much."
        case .ceilingInvalid: "Enter an amount in dollars, more than 0."
        case .nameContainsToken: "Give it a name that does not include the token."
        case .checkWorks: "The token works"
        case .helperNotRunning: "Agents are not running on this Mac, so Leverage cannot check the token."
        case .failRejected: "{provider} rejected this token."
        case .failUnreachable: "{provider} could not be reached. Check this Mac's internet connection."
        case .failTimedOut: "{provider} took too long to check the token."
        case .failStore: "Leverage could not access this Mac’s Keychain. Check Keychain access and try again."
        case .failProvider: "Check the token’s provider and add it again. Remove the old token first if it is listed."
        case .failAnswer: "{provider} could not complete the token check."
        case .failMissing: "This token is missing on this Mac."
        }
    }

    /// The line a failed Verify of a token leaves: a token its provider
    /// turned down, or one missing on this Mac, no longer works.
    static func verifyFailureLine(for failure: HelperCheckFailure?, provider: String) -> String {
        if failure == .rejected || failure == .notSignedIn { return CredentialsCopy.tokenStopped.text }
        return failureLine(for: failure, provider: provider)
    }

    static func failureLine(for failure: HelperCheckFailure?, provider: String) -> String {
        let copy: Self
        switch failure {
        case .rejected: copy = .failRejected
        case .unreachable: copy = .failUnreachable
        case .timedOut: copy = .failTimedOut
        case .tokenStoreUnavailable: copy = .failStore
        case .providerMismatch: copy = .failProvider
        case .noAnswer: copy = .failAnswer
        case .notSignedIn: copy = .failMissing
        default: return CredentialsCopy.failedGeneric.text
        }
        return copy.filled(["provider": provider])
    }
}
