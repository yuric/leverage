import Foundation

/// The owner-facing sentences of the Live app card (FR-181, FR-187, HA-16).
/// The wording of the steps, "Open Docker to build this app." and the
/// health check failure are the sub-PRD's "Live app card states". A sentence
/// with a `{name}` in it is filled in by `filled(_:)`.
enum LiveAppCopy: OwnerFacingCopy {
    case title

    // The four steps, as the checklist names them and as the current step.
    case stepBuild, stepUpload, stepDatabase, stepCheck
    case doingBuild, doingUpload, doingDatabase, doingCheck
    case stepDone, stepCurrent, stepNotYet, stepRow, checklistLabel
    case seconds, minutes, minutesSeconds, hours, hoursMinutes, elapsedLabel

    // A step that failed, and why.
    case failBuild, failUpload, failDatabase, failCheck, failureWithReason, failureAlone
    case snapshotFailure
    case snapshotNoHelper, snapshotNotAFolder, snapshotCopyFailed
    case stopManifest, stopBuildFailed, stopSnapshotChanged, stopGrantRefused
    case failPush, failHealthCheck, failHostingUnreachable, failReceipt, failNoHelper, failApprovedImageUnavailable

    // Build not possible: what to start.
    case buildDockerNotRunning, buildDockerNotInstalled, buildDockerUnsupported, buildNoHelper, buildBundledToolsUnavailable, buildUnknown

    // The other states.
    case waitingForReview, waitingForApproval, checkingBeforeApproval, digestLabel
    case livePrivate, liveShared, liveNoDetails, databaseFull, addressLabel, qrLabel
    case goneRemoved, goneWaived, goneCancelled, unknownStep
    // A Share or Remove app the helper has not yet reported (FR-187).
    case makingShared, makingPrivate, removing, renaming
    // A Share change that ended with no confirmed result (FR-187).
    case liveUnconfirmed, makePrivate, makePrivateHint

    // The buttons, and what VoiceOver reads for each.
    case approveDeploy, stop, waive, tryAgain, returnForRework, open, copy, copyLink, share, removeApp
    case approveDeployHint, stopHint, waiveHint, tryAgainHint, returnForReworkHint, openHint, copyHint
    case shareIsOff, shareIsOn, removeAppHint
    case removeQuestion, removeExplanation, keepApp
    // Rename (FR-205, HA-28).
    case rename, renameHint, renameQuestion, renameNameLabel, renameNameHint, renameAddressLabel, renameAddressNote
    case renameWarning, renameConfirm, renameCancel
    case renameEmpty, renameTooLong, renameBadCharacters, renameBadEnds, renameDoubleHyphen, renameBlocked

    var text: String {
        switch self {
        case .title: "Live app"

        case .stepBuild: "Build on this Mac"
        case .stepUpload: "Upload to Leverage"
        case .stepDatabase: "Start the database"
        case .stepCheck: "Check it answers"
        case .doingBuild: "Building on this Mac…"
        case .doingUpload: "Uploading to Leverage…"
        case .doingDatabase: "Starting the database…"
        case .doingCheck: "Checking it answers…"
        case .stepDone: "done"
        case .stepCurrent: "in progress"
        case .stepNotYet: "not started yet"
        case .stepRow: "{step}, {progress}"
        case .checklistLabel: "Steps to put the app online"
        case .seconds: "{s} s"
        case .minutes: "{min} min"
        case .minutesSeconds: "{min} min {s} s"
        case .hours: "{h} h"
        case .hoursMinutes: "{h} h {min} min"
        case .elapsedLabel: "Time so far: {time}"

        case .failBuild: "Couldn't build it on this Mac"
        case .failUpload: "Couldn't upload it to Leverage"
        case .failDatabase: "Couldn't start the database"
        case .failCheck: "Couldn't put it online"
        case .failureWithReason: "{step}: {reason}."
        case .failureAlone: "{step}."
        case .snapshotFailure: "Couldn't copy the work for its review"
        case .snapshotNoHelper: "Leverage wasn't running on this Mac"
        case .snapshotNotAFolder: "where the work is isn't a folder on this Mac"
        case .snapshotCopyFailed: "the folder couldn't be copied"
        case .stopManifest: "the app's manifest is missing or not valid"
        case .stopBuildFailed: "the build stopped with an error"
        case .stopSnapshotChanged: "the work changed after its review, so it wasn't built"
        case .stopGrantRefused: "Leverage's hosting turned the upload down"
        case .failPush: "the upload didn't finish"
        case .failHealthCheck: "the app didn't answer its health check within 2 minutes"
        case .failHostingUnreachable: "Leverage's hosting couldn't be reached"
        case .failReceipt: "the confirmation from Leverage's hosting didn't check out"
        case .failNoHelper: "Leverage stopped on this Mac before it finished"
        case .failApprovedImageUnavailable:
            #if LEVERAGE_PUBLIC_RELEASE
            // An approval made while Leverage built with Docker has no build
            // this version can upload; the owner sends it back and approves anew.
            "the approved build is missing or damaged on this Mac, or was made with Docker by an earlier Leverage"
            #else
            "the approved build is missing or damaged on this Mac"
            #endif

        case .buildDockerNotRunning: "Open Docker to build this app."
        case .buildBundledToolsUnavailable: "Reinstall Leverage on this Mac to restore its built-in image tools."
        case .buildDockerNotInstalled: "Install Docker Desktop, then open it, to build this app."
        case .buildDockerUnsupported:
            "Docker needs the containerd image store. Turn it on in Docker Desktop's settings."
        case .buildNoHelper: "Open Leverage on this Mac to build this app."
        case .buildUnknown: "This app can't be built on this Mac right now."

        case .waitingForReview: "It goes online after the work passes its review and you approve the deploy."
        case .waitingForApproval: "Built on this Mac. It goes online when you approve it."
        case .checkingBeforeApproval: "Your rules are checking this deploy before it asks for your approval."
        case .digestLabel: "Image digest"
        case .livePrivate: "Online. Only you can open it."
        case .liveShared: "Online. Anyone with the link can open it."
        case .liveNoDetails: "The app is online."
        case .databaseFull: "The app's database is full."
        case .addressLabel: "Address"
        case .qrLabel: "QR code of the app's address, to open it on a phone"
        case .goneRemoved: "No app left. The app, its database and its images were taken down."
        case .goneWaived: "No app left. Deploy a live app was waived."
        case .goneCancelled: "No app left. The task was cancelled."
        case .unknownStep: "This version of Leverage can't show where this app stands."
        case .makingShared: "Making it shared…"
        case .makingPrivate: "Making it private…"
        case .removing: "Removing the app…"
        case .renaming: "Renaming the app…"
        case .liveUnconfirmed: "Online. Leverage couldn't confirm who can open it. Make it private to be sure."
        case .makePrivate: "Make private"
        case .makePrivateHint: "Make the app private, so only you can open it"

        case .approveDeploy: "Approve deploy"
        case .stop: "Stop"
        case .waive: "Waive"
        case .tryAgain: "Try again"
        case .returnForRework: "Return for rework"
        case .open: "Open"
        case .copy: "Copy"
        case .copyLink: "Copy link"
        case .share: "Share"
        case .removeApp: "Remove app"
        case .approveDeployHint: "Approve deploy of this build"
        case .stopHint: "Stop Deploy a live app"
        case .waiveHint: "Waive Deploy a live app"
        case .tryAgainHint: "Try that step again"
        case .returnForReworkHint: "Return the task for rework"
        case .openHint: "Open the app in your browser"
        case .copyHint: "Copy the app's address"
        case .shareIsOff: "Share: off. Turn on to let anyone with the link open the app"
        case .shareIsOn: "Share: on. Turn off to make the app private"
        case .removeAppHint: "Remove the app, its database and its images"
        case .removeQuestion: "Remove this app?"
        case .removeExplanation: "The app, its database and its images are taken down. This can't be undone."
        case .keepApp: "Keep app"

        case .rename: "Rename"
        case .renameHint: "Rename the app, which gives it a new address"
        case .renameQuestion: "Rename this app?"
        case .renameNameLabel: "New name"
        case .renameNameHint: "1 to 42 lowercase letters, digits and hyphens"
        case .renameAddressLabel: "The new address"
        case .renameAddressNote: "Leverage adds a hyphen and four random letters and digits to your name."
        case .renameWarning: "The old address and its QR code stop working and are never used again."
        case .renameConfirm: "Rename app"
        case .renameCancel: "Keep name"
        case .renameEmpty: "Type a name."
        case .renameTooLong: "Use 42 characters or fewer."
        case .renameBadCharacters: "Use only lowercase letters, digits and hyphens."
        case .renameBadEnds: "Start and end with a letter or a digit."
        case .renameDoubleHyphen: "Use one hyphen at a time."
        case .renameBlocked: "This name can't be used. Choose another."
        }
    }
}
