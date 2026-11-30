import Foundation

/// The owner-facing sentences of the sign-in screen (IN-2, MA-5).
enum SignInCopy: OwnerFacingCopy {
    case onlineRequired, offlineUntil
    case createTitle, createBody, signInTitle, signInBody
    case emailLabel, emailPlaceholder, passwordLabel, passwordHintCreate
    case createButton, signInButton, busy
    case hostedTitle, hostedBody, signup, recover, hostedRejected, wrongOwner, rateLimited, accountsUnavailable
    case localPasswordTitle, localPasswordBody, localPasswordLabel, localPasswordTryAgain, useAnotherAccount, unlock
    case localPasswordRateLimited
    case clockPausedTitle, clockPausedBody

    // Why it did not work.
    case wrongDetails, cannotReach, alreadyCreated, invalidDetails, somethingWentWrong

    static func offlineStatus(until deadline: Date) -> String {
        "\(Self.offlineUntil.text) \(deadline.formatted(date: .abbreviated, time: .shortened))."
    }

    static func localPasswordWait(seconds: Int) -> String {
        let wait = Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .wide))
        return "Too many attempts. Wait \(wait) and try again."
    }

    var text: String {
        switch self {
        case .hostedTitle: "Sign in with Leverage"
        case .hostedBody: "Use your verified Leverage account to open this Mac’s workspace."
        case .localPasswordTitle: "Open this Mac’s workspace"
        case .localPasswordBody: "Enter the earlier password you used to sign in to Leverage on this Mac."
        case .localPasswordLabel: "Earlier password"
        case .localPasswordTryAgain: "Check the earlier password and try again in a moment."
        case .localPasswordRateLimited: "Too many attempts. Wait and try again."
        case .useAnotherAccount: "Use another account"
        case .unlock: "Open workspace"
        case .clockPausedTitle: "Workspace paused"
        case .clockPausedBody:
            "Check the date and time on this Mac, or connect to the internet so Leverage can verify your account."
        case .signup: "Create an account"
        case .recover: "Forgot password?"
        case .hostedRejected: "Sign in with the email and password for your verified Leverage account."
        case .wrongOwner: "This workspace belongs to another Leverage account. Sign in with that account."
        case .rateLimited: "Too many attempts. Wait a few minutes and try again."
        case .accountsUnavailable: "Leverage couldn’t check your account. Check your connection and try again."
        case .onlineRequired: "Connect to the internet to renew access to this workspace."
        case .offlineUntil: "Working offline. Connect to the internet before"
        case .createTitle: "Create your sign-in"
        case .createBody:
            "Leverage keeps its work on this Mac. This email address and password are how you sign in to it."
        case .signInTitle: "Sign in"
        case .signInBody: "Sign in to Leverage on this Mac."
        case .emailLabel: "Email address"
        case .emailPlaceholder: "name@example.com"
        case .passwordLabel: "Password"
        case .passwordHintCreate: "At least 8 characters. There is no way to reset it, so keep it somewhere safe."
        case .createButton: "Create sign-in"
        case .signInButton: "Sign in"
        case .busy: "One moment…"

        case .wrongDetails: "That email address and password do not match."
        case .cannotReach: "Can't reach Leverage on this Mac, so you can't sign in yet. Try again in a moment."
        case .alreadyCreated: "A sign-in already exists on this Mac. Sign in with it instead."
        case .invalidDetails: "Use an email address and a password of at least 8 characters."
        case .somethingWentWrong: "Something went wrong while signing in. Try again."
        }
    }
}
