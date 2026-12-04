import Foundation

/// The owner-facing sentences of the sign-in screen (IN-2, MA-5).
enum SignInCopy: OwnerFacingCopy {
    case onlineRequired, offlineUntil
    case createTitle, createBody, signInTitle, signInBody
    case emailLabel, emailPlaceholder, passwordLabel, passwordHintCreate
    case createButton, signInButton, busy
    case hostedTitle, hostedBody, signup, recover, hostedRejected, hostedCredentialsRejected
    case wrongOwner, rateLimited, accountsUnavailable
    case localPasswordTitle, localPasswordBody, localPasswordLabel, localPasswordTryAgain, useAnotherAccount, unlock
    case localPasswordRateLimited, accountDeleted, signOutNotRecorded
    case registrationBody, registrationPasswordHint, invalidRegistration, checkEmail, checkEmailBody
    case resend, verificationResent, privacy, terms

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
        case .signup: "Create an account"
        case .recover: "Forgot password?"
        case .hostedRejected: "Sign in again to open this Mac’s workspace."
        case .hostedCredentialsRejected:
            "Check your email and password. If you lost your verification email, "
                + "use “Forgot password?” to verify your address and set a new password."
        case .registrationBody:
            "You can delete your account from your account page on the web or from Settings in Leverage for Mac."
        case .registrationPasswordHint: "Use at least 12 characters and at most 72 bytes."
        case .invalidRegistration: "Enter a valid email address and a password that meets the requirements."
        case .checkEmail: "Check your email"
        case .checkEmailBody:
            "Open the verification link in your browser and enter the password you used to register. "
                + "Then sign in here. If you already have an account, sign in or reset your password."
        case .resend: "Resend"
        case .verificationResent:
            "Check your inbox and spam folder for the latest verification email. "
                + "If it hasn’t arrived, wait 15 minutes before trying Resend again."
        case .privacy: "Privacy"
        case .terms: "Terms"
        case .accountDeleted:
            "Your Leverage account is deleted. This Mac’s workspace stays here, locked to the deleted account."
        case .signOutNotRecorded:
            "This Mac couldn’t save your sign-out. If you quit Leverage now, this workspace may open again without signing in."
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
