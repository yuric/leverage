import Foundation
import LeverageKit

/// The owner-facing sentences of the Credentials screen and of the Add
/// credential pop-up (MA-8, MA-17, MA-26, MA-27, PV-4, PV-5, CL-19). A
/// sentence with a `{name}` in it is filled in by `filled(_:)`. The words
/// come from the mockup where it draws them.
enum CredentialsCopy: OwnerFacingCopy {
    // The list.
    case loading, empty, header, addCredential
    case setupEnded, connectedBeforeEdit, connectedBeforeRemove
    case setupWaitingForInstall, setupWaitingForSignIn
    case unfinishedLogins, setupChecking, setupFailure, setupInterrupted, resume, editName, retrySetup, unfinishedSlot
    case kindLogin, kindToken
    case statusSignedOut
    case usageReady, usageSignedOut
    case verify, verifying, verifyAll, refresh, readingUsage
    case noTokens, active, rowActions, rename, renaming, renameField, remove, removing
    case removeTitle, removeMessage, inUse, cleanupFailed
    case unavailable, noReader, untestedVersion, lookedSignedOut, tokenStopped, tokenUse, handoffModel
    // A token that carries out work (FR-069, FR-077, FR-082).
    case tokenModel, tokenCeiling, tokenKeyReadable, tokenNoModel, changeCeiling, saveCeiling, savingCeiling
    case percentUsed, resetsAt, resetsAvailable, resetsBadge, resetCount, resetExpiry, readAge
    case resetFiveHour, resetWeekly, resetPerModel, resetFull
    case metricWeekly, metricFiveHour, metricAccessibilityReset
    // At its limit, and Sign in again on a signed-out login (HM-45, HM-47).
    case usageLimitUntil, usageLimitNoTime, limitPill, limitPillUntil, statusLimited, signInAgain

    // The pop-up's two steps.
    case sheetTitle, stepPick, stepName
    case nameLabel, namePlaceholder, nameHint, nameRequired
    case added, addedOnePerMac, switchBrowserAccount, switchBrowserAccountReauth, duplicateAccountEmail, back, cancel, signIn, retry

    // The check list and what it waits for.
    case checkInstalled, checkSignedIn, checkAnswers
    case stateWaiting, stateWorking, statePassed, stateFailed
    case waitingSignIn, waitingSignInCode, signInCodeLabel, submitSignInCode, signInCodeHelperDown
    case installAsk, installCant, installButton, installing, installRechecking, installFailed, installRetry, installCheckStatus
    case installStillWaiting, installStatusUnavailable, installAddressRejected, installDownloadFailed
    case installCheckingStatus, installQueued, installQueuedCheckStatus, installQueuedRetry, installPendingRetry
    case installStatusRetry, installRequestMissing, installCantAfterFailure
    case installExecutableMissing, installVersionFailed, installExecutionFailed, installExecutionTimedOut
    case manualCommand, manualVendorScript, manualArchive, manualRecheck, manualContinues, copyCommand, copyLink, copyShortcut, installCopied

    // One line for a check that failed.
    case failNotInstalled, failNotSignedIn, failNoAnswer, failRejected, failUnreachable, failTimedOut, failedGeneric
    case errorDetails

    var text: String {
        switch self {
        case .unfinishedLogins: "Unfinished logins"
        case .setupWaitingForInstall: "Waiting for installation"
        case .setupWaitingForSignIn: "Waiting for sign-in"
        case .setupEnded: "That setup ended. Choose Sign in to start again."
        case .connectedBeforeRemove: "This login connected before it could be removed. Use Remove on the connected login."
        case .connectedBeforeEdit: "This login connected before the name changed. Use Rename on the connected login."
        case .setupChecking: "Checking"
        case .setupFailure: "Setup failed"
        case .setupInterrupted: "Setup interrupted"
        case .resume: "Resume"
        case .editName: "Edit name"
        case .retrySetup: "Login setup stopped. Retry to start a new check."
        case .unfinishedSlot: "{name} is the unfinished {provider} login on this Mac. Resume or edit it in Credentials."
        case .loading: "Loading credentials…"
        case .empty: "No logins yet. Add one so an agent can run on it."
        case .header: "The order they take over in is set on Handoff."
        case .addCredential: "Add credential"
        case .kindLogin: "Login"
        case .kindToken: "API token"
        case .statusSignedOut: "Signed out"
        case .usageReady: "Signed in and answering."
        case .usageSignedOut: "Not signed in."
        case .verify: "Verify"
        case .verifying: "Checking…"
        case .verifyAll: "Verify all"
        case .refresh: "Refresh"
        case .readingUsage: "Reading usage…"
        case .noTokens: "No API tokens yet."
        case .active: "Active"
        case .rowActions: "Actions for {name}"
        case .rename: "Rename"
        case .renaming: "Renaming…"
        case .renameField: "Name"
        case .remove: "Remove"
        case .removing: "Removing…"
        case .removeTitle: "Remove {name}?"
        case .removeMessage: "You can add this account again from Credentials."
        case .inUse: "{name} is in use by an agent or by work that is not finished."
        case .cleanupFailed: "The account was removed. Its saved sign-in or token may still be on this Mac."
        case .unavailable: "Unavailable right now."
        case .noReader: "Unavailable. Leverage does not read usage for {provider} yet."
        case .untestedVersion: "Unavailable. Leverage has not been checked with {tool} {version} yet."
        case .lookedSignedOut: "Looked signed out when last read. Choose Verify to check."
        case .tokenStopped: "This token no longer works. Remove it and add it again."
        case .tokenUse: "Not used for work yet. Leverage checks it and shows what its provider reports."
        case .handoffModel: "Uses {model} when work moves here from another provider"
        case .tokenModel: "Runs {model}"
        case .tokenCeiling: "A run stops when it has spent {amount}."
        case .tokenKeyReadable: "Commands a build runs can read this token."
        case .tokenNoModel: "Not used for work: it has no model. Remove it and add it again to choose one."
        case .changeCeiling: "Change spend ceiling"
        case .saveCeiling: "Save"
        case .savingCeiling: "Saving…"
        case .percentUsed: "{percent} used"
        case .resetsAt: "Resets {time}."
        case .resetsAvailable: "Available resets: {resets}"
        case .resetsBadge: "Resets: {resets}"
        case .resetCount: "{count} {kind}"
        case .resetExpiry: "{reset}, expires {time}"
        case .readAge: "Last read {age}."
        case .resetFiveHour: "5-hour"
        case .resetWeekly: "weekly"
        case .resetPerModel: "per-model"
        case .resetFull: "full"
        case .metricWeekly: "Weekly"
        case .metricFiveHour: "5-hour"
        case .metricAccessibilityReset: "{percent} used, resets {time}"
        case .usageLimitUntil: "At its limit until {time}."
        case .usageLimitNoTime: "At its limit. {provider} did not say when it is available again."
        case .limitPill: "Limit"
        case .limitPillUntil: "Limit · {time}"
        case .statusLimited: "At its limit"
        case .signInAgain: "Sign in again"

        case .sheetTitle: "Add credential"
        case .stepPick: "Step 1 of 2. Which provider?"
        case .stepName: "Step 2 of 2. Name it and sign in."
        case .nameLabel: "Name for this {provider} login"
        case .namePlaceholder: "Personal"
        case .nameHint: "When you choose Sign in, we check that the {provider} tool is installed, signed in and answering."
        case .nameRequired: "Give it a name."
        case .added: "Added"
        case .addedOnePerMac: "{provider} takes one login per Mac, and this Mac has it."
        case .switchBrowserAccount: "You already have a {provider} login. Make sure your browser is signed in to the account you want to add."
        case .switchBrowserAccountReauth: "You have multiple {provider} logins. Make sure your browser is signed in to the account for {name}."
        case .duplicateAccountEmail: "Another {provider} login uses this email and shares its usage limit."
        case .back: "Back"
        case .cancel: "Cancel"
        case .signIn: "Sign in"
        case .retry: "Retry"

        case .checkInstalled: "{tool} is installed"
        case .checkSignedIn: "You are signed in to {tool}"
        case .checkAnswers: "{tool} answers a short test"
        case .stateWaiting: "Waiting"
        case .stateWorking: "In progress"
        case .statePassed: "Done"
        case .stateFailed: "Failed"
        case .waitingSignIn: "Waiting for you to sign in in the window that opened"
        case .waitingSignInCode: "Finish signing in to {tool} in your browser. If you get an authorization code, paste it here."
        case .signInCodeLabel: "Authorization code"
        case .submitSignInCode: "Submit"
        case .signInCodeHelperDown: "Agents are not running on this Mac, so Leverage cannot send the authorization code."
        case .installAsk: "{tool} is not installed. Leverage can install it from {source}."
        case .installCant: "Leverage can't install {tool} yet. Install it, and Leverage continues on its own."
        case .installCantAfterFailure: "Install {tool} manually, then choose Retry to check it again."
        case .installButton: "Install"
        case .installing: "Installing {tool}…"
        case .installRechecking: "Checking for {tool}…"
        case .installFailed: "The install did not finish. Try again."
        case .installRetry: "Retry install"
        case .installCheckStatus: "Check install status"
        case .installCheckingStatus: "Checking install status…"
        case .installQueued: "Waiting for the helper to start the installer…"
        case .installQueuedCheckStatus: "The helper hasn’t started the installer. Check its status or install manually."
        case .installQueuedRetry: "The helper hasn’t started the installer. Restart Leverage or install manually."
        case .installPendingRetry: "The installer may still be running. If it stopped, restart Leverage or install manually. Retry install can replace a stalled request 15 minutes after pickup."
        case .installStatusRetry: "Leverage couldn’t read the install status. Retry install or use the manual command."
        case .installRequestMissing: "The install request is no longer available. Retry install."
        case .installStillWaiting: "Leverage stopped waiting for the installer. You can check its status."
        case .installStatusUnavailable: "Leverage couldn’t check the installer. Check its status to try again."
        case .installAddressRejected: "Leverage refused the download: its address or its signature is not the vendor’s."
        case .installDownloadFailed: "Leverage couldn’t download the installer. Check your connection and try again."
        case .installExecutableMissing: "The installer finished, but Leverage couldn’t find the executable."
        case .installVersionFailed: "Leverage found the executable, but its version check failed."
        case .installExecutionFailed: "Leverage couldn’t prepare or run the installer."
        case .installExecutionTimedOut: "The installer took too long to run."
        case .manualCommand: "Or paste this command into Terminal."
        case .manualVendorScript: "Or paste the vendor’s own command into Terminal. Unlike Install, the vendor’s script may also change your shell’s startup file and add other command names."
        case .manualContinues: "Leverage continues when it finds the tool."
        case .manualRecheck: "After installing, choose Retry next to Cancel to check the tool again."
        case .manualArchive: "Download and unpack the archive, then put {program} in ~/.local/bin as {executable} and make it executable."
        case .copyCommand: "Copy command"
        case .copyShortcut: "Copy to the clipboard (Shift-Command-C)"
        case .copyLink: "Copy link"
        case .installCopied: "Copied"

        case .failNotInstalled: "{tool} is not installed."
        case .failNotSignedIn: "{tool} is not signed in."
        case .failNoAnswer: "{tool} did not answer the short test."
        case .failRejected: "{tool} turned the short test down."
        case .failUnreachable: "{tool} could not be reached. Check this Mac's internet connection."
        case .failTimedOut: "{tool} took too long."
        case .failedGeneric: "Something stopped the checks. Try again."
        case .errorDetails: "Details"
        }
    }
}
