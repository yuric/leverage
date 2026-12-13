import Foundation
import LeverageKit

/// The owner-facing sentences of the window around the screens: the pane,
/// the toolbar, the health line, the start-up screens, and one sentence for
/// each refusal and each transport error (MA-19), which every screen uses.
enum ShellCopy: OwnerFacingCopy {
    // The app and its window.
    case appName, moreDestinations
    case tabBoard, tabNeedsYou, tabChat, tabDecided, tabActivity, tabAgents, tabCredentials, tabHandoff, tabImaginarium, tabRules
    case projects, allProjects, manageProjects, manageProjectsAccessibility
    case addTask, backToBoard, signOut
    case account, accountMenu, subscription, settings
    case updateApp, updateAppVersion, updateOpenFailed, updateNoLongerAvailable, updateBundleChanged, updateBusy
    case updateFeedUnreachable, updateFeedUnreadable, updateDownloadFailed, updateExtractionFailed, updateVerificationFailed, updateInstallFailed
    case updateMacOSTooOld, updateFailedUnknown, updateOpenDownload, updateCancel
    case updateWhySourceBuild, updateWhyNotInApplications, updateWhyChangedSinceLaunch, updateWhyNeedsDownload

    // The health line at the foot of the pane (MA-23).
    case healthChecking, healthRunning, healthLate, healthAgentsStopped, healthUnreachable
    case healthBackupLate, healthNoOrchestrator, healthOrchestratorOffline
    case tryAgain

    // The screens before the app is ready (PK-3).
    case startingTitle, startingBody
    case dockerMissingTitle, dockerMissingBody, getDockerDesktop, checkAgain
    case dockerStartingTitle, dockerStartingBody
    case dockerNotStartingTitle, dockerNotStartingBody
    case imageMissingTitle, imageMissingBody
    case updateRequired, approvedReplacement, noReplacement, downloadReplacement, findSavedExport
    case releaseUnavailable, retryReleaseCheck, releaseHelp, showSavedExport, chooseSavedExport
    case newerSchemaTitle, newerSchemaBody
    case serverFailedTitle, serverFailedBody, servicesUnavailableTitle, servicesUnavailableBody
    case databasePasswordsMissingTitle, databasePasswordsMissingBody
    case cannotReachTitle, cannotReachBody

    // One sentence for each refusal code (MA-19, MA-28).
    case refusalInvalidBuildCommands, buildCommandsUnavailable
    case refusalLeaseExpired, refusalTaskCancelled, refusalNotHolder, refusalForbidden, refusalInvalidState
    case refusalPending, refusalOnHold, refusalBriefingNotAcknowledged, refusalBriefingChanged
    case refusalCriteriaIncomplete, refusalBlockedByRule, refusalCredentialInUse, refusalDuplicateName
    case refusalDependencyCycle, refusalMentionLimit, refusalUnblockFirst
    case refusalNotEligible, refusalAddTaskLimit, refusalAgentLimit

    // One sentence for each transport error.
    case transportAccountMismatch, transportServiceUnavailable
    case transportMalformed, transportUnauthenticated, transportNotFound, transportKeyReused, transportInvalid, transportBoardReadLimit

    // Anything else.
    case cannotReach, somethingWentWrong

    case workspaceLocked, deviceSessionExpired, earlierPasswordRequired, earlierPasswordRateLimited

    var text: String {
        switch self {
        case .appName: "Leverage"
        case .moreDestinations: "More"
        case .tabBoard: "Task board"
        case .tabNeedsYou: "Needs you"
        case .tabChat: "Chat"
        case .tabDecided: DecidedCopy.title.text
        case .tabActivity: ActivityCopy.title.text
        case .tabAgents: "Agents"
        case .tabCredentials: "Credentials"
        case .tabHandoff: "Handoff"
        case .tabImaginarium: "Imaginarium"
        case .tabRules: RulesCopy.title.text
        case .projects: ProjectsCopy.title.text
        case .allProjects: "All projects"
        case .manageProjects: "Manage"
        case .manageProjectsAccessibility: "Manage projects"
        case .addTask: "Add task"
        case .backToBoard: "Back to the task board"
        case .signOut: "Sign out"
        case .updateApp: "Update App"
        case .updateAppVersion: "Update Leverage to {release}"
        case .updateOpenFailed: "Leverage could not open the update. Try again."
        case .updateNoLongerAvailable: "This update is no longer available."
        case .updateBundleChanged: "This copy of Leverage changed on disk. Quit and reopen Leverage before updating."
        case .updateBusy: "An update is already open. Finish or cancel it before trying again."
        case .updateFeedUnreachable:
            "Leverage could not reach the release feed, so it could not look for the update. Check your connection and try again."
        case .updateFeedUnreadable:
            "The release feed could not be read or did not pass verification. Nothing was installed. Try again later, or open the verified download."
        case .updateDownloadFailed:
            "The update download failed or was interrupted. Nothing was installed. Try again."
        case .updateExtractionFailed:
            "The update downloaded but could not be unpacked. Nothing was installed. Try again, or open the verified download."
        case .updateVerificationFailed:
            "The downloaded update did not pass verification. Nothing was installed. Try again, or open the verified download."
        case .updateInstallFailed:
            "The update could not be installed. Try again, or open the verified download."
        case .updateMacOSTooOld: "This update needs a newer version of macOS than this Mac has. Nothing was installed."
        case .updateFailedUnknown: "The update could not be finished. {detail}"
        case .updateOpenDownload: "Open Download"
        case .updateCancel: "Cancel"
        case .updateWhySourceBuild:
            "This copy of Leverage is a source build, so it cannot update itself. The verified download opened in your browser."
        case .updateWhyNotInApplications:
            "Leverage updates itself only when it is /Applications/Leverage.app or Applications/Leverage.app in your home folder. The verified download opened in your browser."
        case .updateWhyChangedSinceLaunch:
            "The copy of Leverage on disk changed since it opened, so it cannot update itself. The verified download opened in your browser."
        case .updateWhyNeedsDownload:
            "This release is installed from its download, not from inside the app. The verified download opened in your browser."
        case .account: "Account"
        case .accountMenu: "Subscription, settings and sign out"
        case .subscription: "Subscription"
        case .settings: "Settings"

        case .healthChecking: "Checking…"
        case .healthRunning: "System is running"
        case .healthLate: "Background work is late"
        case .healthAgentsStopped: "Agents are not running on this Mac"
        case .healthUnreachable: "Can't reach Leverage on this Mac"
        case .healthBackupLate: "The daily backup is late"
        case .healthNoOrchestrator: "No agent is set up to check tasks. Connect one in Agents."
        case .healthOrchestratorOffline: "The agent that checks tasks is not running."
        case .tryAgain: "Try again"

        case .startingTitle: "Starting Leverage"
        case .startingBody:
            #if LEVERAGE_MANAGED_CANDIDATE || LEVERAGE_PUBLIC_RELEASE
            "Preparing your workspace on this Mac. The first launch can take a few minutes."
            #else
            "Getting the server ready on this Mac. This takes a few seconds."
            #endif
        case .dockerMissingTitle: "Leverage needs Docker Desktop"
        case .dockerMissingBody:
            "Leverage keeps your work in a small server that runs in Docker Desktop on this Mac. Install Docker Desktop, open it once, then check again."
        case .getDockerDesktop: "Get Docker Desktop"
        case .checkAgain: "Check again"
        case .dockerStartingTitle: "Starting Docker Desktop"
        case .dockerStartingBody: "This can take a minute. Leverage opens by itself when Docker Desktop is ready."
        case .dockerNotStartingTitle: "Docker Desktop did not start"
        case .dockerNotStartingBody:
            "Open Docker Desktop yourself and wait until it says it is running, then check again."
        case .imageMissingTitle: "This copy of Leverage was not built on this Mac."
        case .imageMissingBody: "The server it needs is not in Docker on this Mac. Build the app again on this Mac, then open it."
        case .updateRequired: "Update required"
        case .approvedReplacement: "Download the approved replacement and install it from Finder."
        case .noReplacement: "This build has been withdrawn or is too old. A replacement is not available yet."
        case .downloadReplacement: "Download for Mac"
        case .findSavedExport: "Find a saved export"
        case .releaseUnavailable: "Could not verify this build"
        case .retryReleaseCheck: "Connect to the internet and try again. Your workspace is still on this Mac."
        case .releaseHelp: "Get help"
        case .showSavedExport: "Show in Finder"
        case .chooseSavedExport: "Choose a workspace export you previously saved."
        case .newerSchemaTitle: "A newer version of Leverage is required"
        case .newerSchemaBody: "This build cannot open the database on this Mac. Install a compatible release from Finder. Your workspace has been preserved."
        case .serverFailedTitle: "Leverage could not start"
        case .serverFailedBody:
            #if LEVERAGE_PUBLIC_RELEASE
            "The workspace could not start. Try again. Details are in logs/native-workspace.log in Leverage's support folder."
            #elseif LEVERAGE_MANAGED_CANDIDATE
            "The workspace could not start. Try again. Details are in logs/app.log in the Leverage Managed Candidate support folder."
            #else
            "Something stopped the server from starting. Check that Docker Desktop is running, then try again. The reason is in logs/app.log in Leverage's support folder."
            #endif
        case .databasePasswordsMissingTitle: "Leverage's database needs its password back"
        case .databasePasswordsMissingBody:
            "Your work is still in Docker on this Mac, but the file in Leverage's support folder that held the database's passwords is gone. Leverage changed nothing. DEPLOY.md, under \"If the server folder was lost\", says how to get it back; then try again."
        case .servicesUnavailableTitle: "Leverage could not use its folder"
        case .servicesUnavailableBody:
            "Leverage keeps its files in its support folder on this Mac and could not use it. Check that the folder can be written, then quit and open Leverage again. The reason is in logs/app.log in that folder when it can be written."
        case .cannotReachTitle: "Can't reach Leverage on this Mac"
        case .cannotReachBody:
            #if LEVERAGE_MANAGED_CANDIDATE || LEVERAGE_PUBLIC_RELEASE
            "The workspace did not answer. Try again."
            #else
            "The server did not answer. Check that Docker Desktop is running, then try again."
            #endif

        case .refusalLeaseExpired: "The agent stopped responding, so the task went back to waiting."
        case .refusalTaskCancelled: "That task was cancelled."
        case .refusalNotHolder: "That task is with another agent."
        case .refusalForbidden: "That is not allowed."
        case .buildCommandsUnavailable: "Build commands are no longer available for this project. Your changes were not saved."
        case .refusalInvalidBuildCommands: "Check the build commands. Use a program name and single spaces between arguments. Some programs and special characters are blocked."
        case .refusalInvalidState: "That can't be done to the task as it is now."
        case .refusalPending: "That is still being worked on. Check again in a moment."
        case .refusalOnHold: "That task is paused."
        case .refusalBriefingNotAcknowledged: "The agent has not read its briefing yet."
        case .refusalBriefingChanged: "The task changed after the agent read it."
        case .refusalCriteriaIncomplete: "Some of what the task asks for is not done yet."
        case .refusalBlockedByRule: "A rule stops that."
        case .refusalCredentialInUse: "An agent is using that login. Remove the agent first."
        case .refusalDuplicateName: "That name is already used. Pick another."
        case .refusalDependencyCycle: "These Blocked tags would make tasks wait for each other."
        case .refusalMentionLimit: "The agent reached the limit on mentions."
        case .refusalUnblockFirst: "Resolve the task’s Blocked tags first."
        case .refusalAddTaskLimit: "The agent reached a limit on adding tasks."
        case .refusalAgentLimit: "The agent reached a limit on adding agents."
        case .refusalNotEligible: "That agent can't take this task."

        case .transportAccountMismatch: SignInCopy.wrongOwner.text
        case .transportServiceUnavailable: SignInCopy.accountsUnavailable.text
        case .transportMalformed: "That request was not understood. Try again."
        case .transportUnauthenticated: "Your sign-in ended. Sign in again."
        case .transportNotFound: "That is no longer there."
        case .transportKeyReused: "That was already sent with different details. Try again."
        case .transportBoardReadLimit: "Too many board reads. Wait a minute and try again."
        case .transportInvalid: "Something in that is not valid. Check it and try again."
        case .workspaceLocked: "Your workspace is temporarily locked. Try again in a moment."
        case .deviceSessionExpired: "Your workspace session expired. Connect to the internet to reopen it."
        case .earlierPasswordRequired: "Enter the password you used to open this workspace before."
        case .earlierPasswordRateLimited: "Too many attempts. Wait and try again."

        case .cannotReach: "Can't reach Leverage on this Mac. Check that it is running, then try again."
        case .somethingWentWrong: "Something went wrong. Try again."
        }
    }

    /// The sentence for a refusal code.
    static func refusal(_ code: RefusalCode) -> ShellCopy {
        switch code {
        case .leaseExpired: .refusalLeaseExpired
        case .taskCancelled: .refusalTaskCancelled
        case .notHolder: .refusalNotHolder
        case .forbidden: .refusalForbidden
        case .invalidBuildCommands: .refusalInvalidBuildCommands
        case .invalidState: .refusalInvalidState
        case .pending: .refusalPending
        case .onHold: .refusalOnHold
        case .briefingNotAcknowledged: .refusalBriefingNotAcknowledged
        case .briefingChanged: .refusalBriefingChanged
        case .criteriaIncomplete: .refusalCriteriaIncomplete
        case .blockedByRule: .refusalBlockedByRule
        case .credentialInUse: .refusalCredentialInUse
        case .duplicateName: .refusalDuplicateName
        case .notEligible: .refusalNotEligible
        case .dependencyCycle: .refusalDependencyCycle
        case .mentionLimit: .refusalMentionLimit
        case .unblockFirst: .refusalUnblockFirst
        case .addTaskLimit: .refusalAddTaskLimit
        case .agentLimit: .refusalAgentLimit
        case .workspaceLocked: .workspaceLocked
        }
    }

    /// The sentence for a transport error's code.
    static func transport(_ code: TransportErrorCode) -> ShellCopy {
        switch code {
        case .accountMismatch: .transportAccountMismatch
        case .workspaceLocked: .workspaceLocked
        case .localPasswordRequired: .earlierPasswordRequired
        case .localPasswordRateLimited: .earlierPasswordRateLimited
        case .serviceUnavailable: .transportServiceUnavailable
        case .malformed: .transportMalformed
        case .boardReadLimit: .transportBoardReadLimit
        case .unauthenticated: .transportUnauthenticated
        case .deviceSessionExpired: .deviceSessionExpired
        case .notFound: .transportNotFound
        case .keyReused: .transportKeyReused
        case .invalid: .transportInvalid
        }
    }

    /// The sentence for anything a call threw: a refusal or a transport error
    /// by its code, a network failure as "can't reach", and the rest as the
    /// general line. The server's own wording is never shown.
    static func sentence(for error: any Error) -> ShellCopy {
        switch error {
        case LeverageClientError.refused(let refusal): Self.refusal(refusal.code)
        case let error as TransportError: transport(error.code)
        case is URLError: .cannotReach
        default: .somethingWentWrong
        }
    }
}
