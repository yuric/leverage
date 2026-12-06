import Foundation
import LeverageKit

/// The four steps of putting an app online, as the Live app card's checklist
/// names them (FR-181, HA-16).
enum LiveAppStep: Int, CaseIterable, Comparable, Sendable {
    case build, upload, database, check

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Why no app is left: the deploy was waived, the app was taken down, or
/// the task was cancelled.
enum LiveAppGone: Equatable, Sendable {
    case waived, removed, cancelled
}

/// What the card knows of a live app: its address, Share and the change
/// still being made from the task page's `live_app` (the receipt, the
/// helper's reported Share and the owner's unreported choice), and a full
/// database from the hosting service when the public build can read it.
struct LiveAppDetails: Equatable, Sendable {
    var address: URL?
    var shared: Bool
    /// The last Share change ended with no recorded success, and no hosting
    /// read says the app is shared: the card says it cannot tell (FR-187).
    var shareUnconfirmed: Bool = false
    var databaseFull: Bool
    /// A Share on, Share off, Rename or Remove app the helper has not yet reported (FR-187, FR-205).
    var pending: LiveApp.Pending? = nil
}

/// The states of the Live app card (FR-181). Building and deploying is
/// `working`; live and private, shared and database full are `live`.
enum LiveAppState: Equatable, Sendable {
    case waitingForReview
    case snapshotFailed(SnapshotFailureCause?)
    case buildNotPossible(BuildUnavailableCause?)
    /// The current step, when it began, and whether the deploy has started,
    /// after which Waive is offered.
    case working(step: LiveAppStep, since: Date?, deployStarted: Bool)
    case waitingForApproval(digest: String?)
    case live(LiveAppDetails)
    case noAppLeft(LiveAppGone)
    case failedBeforeStart(step: LiveAppStep, cause: DeployStopCause?)
    case failedAfterStart(step: LiveAppStep, cause: DeployFailureCause?)
    /// A step this version of the app does not know.
    case unknown
}

/// The card's buttons, in the order the card shows them.
enum LiveAppButton: CaseIterable, Hashable, Sendable {
    case approveDeploy, stop, waive, tryAgain, returnForRework, open, copyLink, shareOn, shareOff
    /// Share off, offered beside the toggle when it does not already offer it (FR-187).
    case makePrivate
    /// Rename, offered exactly when the server says so (FR-205).
    case rename
    case removeApp
}

/// One line of the checklist.
struct LiveAppStepRow: Equatable, Identifiable, Sendable {
    enum Progress: Equatable, Sendable { case done, current, notYet }

    let step: LiveAppStep
    let name: String
    let progress: Progress
    var id: LiveAppStep { step }

    var accessibilityLabel: String {
        let progress: LiveAppCopy = switch self.progress {
        case .done: .stepDone
        case .current: .stepCurrent
        case .notYet: .stepNotYet
        }
        return LiveAppCopy.stepRow.filled(["step": name, "progress": progress.text])
    }
}

/// The Live app card of a task with Deploy a live app (FR-181): its state,
/// read from the task page (the action's state, the task's open holds, its
/// Needs you items and its events) and from the hosted app when one could
/// be read, and the words and buttons of that state. Pure, so each state is
/// tested without a window.
struct LiveAppCard: Equatable, Sendable {
    let taskID: UUID
    let actionID: UUID
    let state: LiveAppState
    /// Whether the stopped action's Needs you item offers Return for rework.
    let offersReturnForRework: Bool
    /// Whether Share is on: `live_app` says so, or the hosting service's
    /// read of the live app does, which is shown even when the task page has
    /// no record of it (FR-187). It picks Share on or Share off.
    let shared: Bool
    /// Whether the server offers Share on or Share off, Make private, and
    /// Remove app: the card adds no rule of its own to any (FR-181).
    let shareOffered: Bool
    var makePrivateOffered: Bool = false
    let removeOffered: Bool
    /// Whether the server offers Rename (FR-205): off unless it says so.
    var renameOffered: Bool = false
    /// The Needs you item each button answers, at the revision read, so the
    /// server refuses a click on a card whose item has since closed or moved
    /// on. A button with no open item to name has none.
    let bindings: [LiveAppButton: SolutionBinding]
    /// `live_app`'s revision when this card was read, which every command
    /// of the card sends back, so the server refuses a click once the deploy
    /// has an event since (FR-176, FR-181, FR-187). Nil from an older server.
    var revision: Int? = nil

    /// What Approve deploy names (FR-176): the open approval item and the
    /// digest the card shows, so the server refuses it for any other image.
    /// Nil when the read has no such item or digest.
    var approval: SolutionBinding? { bindings[.approveDeploy] }

    /// The card for `page`, or nil when the read has no `live_app`. The
    /// server folds the action, its holds' causes, the receipt and the
    /// owner's Share and Remove app choices into it; `app`, the hosting
    /// service's read, says whether the database is full and, when it says
    /// the live app is shared, that it is (FR-187).
    static func make(page: TaskPage, app: HostedApp?) -> LiveAppCard? {
        guard let live = page.liveApp else { return nil }
        let rework = page.inboxItems.contains {
            $0.kind == .stoppedAction && $0.state == .open && $0.actionID == live.actionID
                && $0.choices.contains(.returnForRework)
        }
        let state = state(of: live, in: page, app: app)
        return LiveAppCard(
            taskID: page.task.id, actionID: live.actionID, state: state,
            offersReturnForRework: rework, shared: shared(live, app: app),
            shareOffered: live.shareOffered, makePrivateOffered: live.makePrivateOffered,
            removeOffered: live.removeOffered, renameOffered: live.renameOffered,
            bindings: bindings(of: live, state: state, in: page), revision: live.revision)
    }

    /// Whether the app is shared: the task page's record, or a hosting read
    /// of the live app that says it is. A lost result can leave the page
    /// saying private while the app is public, never the reverse shown as
    /// private (FR-187).
    static func shared(_ live: LiveApp, app: HostedApp?) -> Bool {
        live.shared || (app?.state == .live && app?.shared == true)
    }

    /// The binding of each button that answers an open Needs you item, in one place.
    static func bindings(of live: LiveApp, state: LiveAppState, in page: TaskPage) -> [LiveAppButton: SolutionBinding] {
        let action = live.actionID
        func binding(_ kind: NeedsYouItem, _ choice: InboxChoice, byAction: Bool = true, itemID: UUID? = nil) -> SolutionBinding? {
            guard let item = page.inboxItems.last(where: {
                $0.kind == kind && $0.state == .open && (!byAction || $0.actionID == action) && (itemID == nil || $0.id == itemID)
            }), let revision = item.revision, item.choices.contains(choice) else { return nil }
            let solution = item.solutions?.first(where: { $0.choice == choice })
            if kind == .deployFailed && choice == .returnForRework && solution == nil { return nil }
            let shown = solution?.shownValues ?? [:]
            return SolutionBinding(itemID: item.id, revision: revision, choice: choice, shownValues: shown)
        }
        var found: [LiveAppButton: SolutionBinding?] = [:]
        switch state {
        case .waitingForApproval:
            if live.step == .waitingForApproval, let approve = approval(of: action, in: page) {
                found[.approveDeploy] = approve
                found[.stop] = SolutionBinding(
                    itemID: approve.itemID, revision: approve.revision, choice: .stop, shownValues: approve.shownValues)
            }
        case .snapshotFailed:
            found[.tryAgain] = binding(.snapshotFailed, .tryAgain, byAction: false)
            found[.waive] = binding(.snapshotFailed, .waive, byAction: false)
        case .buildNotPossible:
            found[.tryAgain] = binding(.buildUnavailable, .tryAgain)
            found[.waive] = binding(.buildUnavailable, .waive)
        case .failedAfterStart(_, .approvedImageUnavailable):
            found[.returnForRework] = binding(.deployFailed, .returnForRework)
        case .failedAfterStart:
            found[.tryAgain] = binding(.deployFailed, .tryAgain)
            found[.waive] = binding(.deployFailed, .waive)
        case .failedBeforeStart:
            found[.waive] = binding(.stoppedAction, .waive)
            found[.returnForRework] = binding(.stoppedAction, .returnForRework)
        default: break
        }
        // An older server opened at most one teardown item. Multiple
        // failures are bound to the explicit selection in the card read.
        let removals = page.inboxItems.filter {
            $0.kind == .appChangeFailed && $0.state == .open && $0.actionID == action && $0.choices.contains(.tryAgain)
        }
        if let target = live.removeRetryItemID ?? (removals.count == 1 ? removals.first?.id : nil) {
            found[.removeApp] = binding(.appChangeFailed, .tryAgain, itemID: target)
        }
        return found.compactMapValues { $0 }
    }

    /// The binding of the deploy's approval: its open approval item, at the
    /// revision read, and the digest the card shows.
    static func approval(of actionID: UUID, in page: TaskPage) -> SolutionBinding? {
        guard let digest = digest(of: actionID, in: page),
              let item = page.inboxItems.last(where: {
                  $0.kind == .approval && $0.state == .open && $0.actionID == actionID
              }),
              let revision = item.revision else { return nil }
        return SolutionBinding(
            itemID: item.id, revision: revision, choice: .approve, shownValues: ["image_digest": .string(digest)])
    }

    private static func state(of live: LiveApp, in page: TaskPage, app: HostedApp?) -> LiveAppState {
        func since(_ type: EventType) -> Date? {
            page.events.last { $0.type == type && $0.subjectID == live.actionID }?.at
        }
        switch live.step {
        case .notStarted, .snapshot:
            return .waitingForReview
        case .build:
            return .working(step: .build, since: since(.actionBuildRequested), deployStarted: false)
        case .waitingForApproval:
            return .waitingForApproval(digest: digest(of: live.actionID, in: page))
        case .uploading:
            return .working(step: .upload, since: since(.actionApproved), deployStarted: false)
        case .deploying:
            return .working(step: step(helperStep: live.helperStep), since: since(.actionStarted), deployStarted: true)
        case .live:
            let full = app?.state == .live && app?.databaseFull == true
            let hosted = app?.state == .live && app?.shared == true
            return .live(LiveAppDetails(
                address: address(of: live, app: app), shared: shared(live, app: app),
                shareUnconfirmed: live.shareUnconfirmed && !hosted, databaseFull: full, pending: live.pending))
        case .failed:
            let holds = Set(page.holds.filter { $0.closedAt == nil }.map(\.reason))
            if holds.contains(.snapshotFailed) {
                return .snapshotFailed(live.cause.flatMap(SnapshotFailureCause.init(rawValue:)))
            }
            if holds.contains(.buildUnavailable) {
                return .buildNotPossible(live.cause.flatMap(BuildUnavailableCause.init(rawValue:)))
            }
            if holds.contains(.deployFailed) {
                let cause = live.cause.flatMap(DeployFailureCause.init(rawValue:))
                return .failedAfterStart(step: step(for: cause), cause: cause)
            }
            let cause = live.cause.flatMap(DeployStopCause.init(rawValue:))
            return .failedBeforeStart(step: cause.map { step(for: $0) } ?? .build, cause: cause)
        case .removed: return .noAppLeft(.removed)
        case .waived: return .noAppLeft(.waived)
        case .cancelled: return .noAppLeft(.cancelled)
        case .unknown: return .unknown
        }
    }

    /// The app's address: the one `live_app` records, or, when the hosting
    /// service's read of the live app answers another, that one, as after an
    /// admin's rename the server has not yet recorded (FR-205, HA-28).
    static func address(of live: LiveApp, app: HostedApp?) -> URL? {
        let recorded = live.address.flatMap(URL.init(string:))
        guard recorded != nil, let read = hostedAddress(of: live, app: app) else { return recorded }
        return read
    }

    /// The address the hosting service's read gives when it is another one
    /// than `live_app` records, for a live card with an address (HA-28).
    static func hostedAddress(of live: LiveApp, app: HostedApp?) -> URL? {
        guard live.step == .live, let recorded = live.address, let app, app.state == .live,
              !app.address.isEmpty, app.address != recorded, let url = URL(string: app.address) else { return nil }
        return url
    }

    /// The image digest the approval binds: the one Record image digest
    /// wrote for this action (FR-174, FR-176).
    static func digest(of actionID: UUID, in page: TaskPage) -> String? {
        page.events.last { $0.type == .actionImageRecorded && $0.subjectID == actionID }?
            .payload["image_digest"]?.stringValue
    }

    // MARK: the steps

    /// The current step of a deploy after its start, from the step the
    /// helper last reported (FR-181): before it reports one, Upload.
    static func step(helperStep: HostedRequestProgress.Step?) -> LiveAppStep {
        switch helperStep {
        case .startDatabase?: .database
        case .healthCheck?: .check
        case .upload?, .snapshot?, .build?, .share?, .rename?, .remove?, nil: .upload
        }
    }

    /// The step a failure before the start stopped at (FR-180).
    static func step(for cause: DeployStopCause) -> LiveAppStep {
        switch cause {
        case .manifestInvalid, .buildFailed, .snapshotChanged: .build
        case .pushGrantRefused: .upload
        }
    }

    /// The step a failure after the start stopped at (FR-180).
    static func step(for cause: DeployFailureCause?) -> LiveAppStep {
        switch cause {
        case .pushFailed?, .noHelperRunning?, .approvedImageUnavailable?: .upload
        case .healthCheckFailed?, .hostingUnreachable?, .receiptInvalid?, nil: .check
        }
    }

    /// The checklist while the app is being built and put online; empty in
    /// every other state.
    var steps: [LiveAppStepRow] {
        guard case .working(let current, _, _) = state else { return [] }
        return LiveAppStep.allCases.map { step in
            let progress: LiveAppStepRow.Progress = step < current ? .done : step == current ? .current : .notYet
            return LiveAppStepRow(step: step, name: LiveAppWords.name(step), progress: progress)
        }
    }

    /// The time the current step has taken, from 30 seconds on (HA-16).
    func elapsed(now: Date) -> String? {
        guard case .working(_, let since?, _) = state else { return nil }
        return LiveAppWords.elapsed(seconds: Int(now.timeIntervalSince(since)))
    }

    // MARK: the words

    var headline: String {
        switch state {
        case .waitingForReview: LiveAppCopy.waitingForReview.text
        case .snapshotFailed(let cause): LiveAppWords.snapshotFailure(cause)
        case .buildNotPossible(let cause): LiveAppWords.buildUnavailable(cause)
        case .working(let step, _, _): LiveAppWords.doing(step)
        // Until a rule's check opens the approval item, there is nothing to approve.
        case .waitingForApproval: (approval == nil ? LiveAppCopy.checkingBeforeApproval : .waitingForApproval).text
        case .live(let details):
            if let pending = details.pending, details.address != nil {
                LiveAppWords.changing(pending)
            } else if details.databaseFull {
                LiveAppCopy.databaseFull.text
            } else if details.address == nil {
                LiveAppCopy.liveNoDetails.text
            } else if details.shareUnconfirmed {
                LiveAppCopy.liveUnconfirmed.text
            } else {
                (details.shared ? LiveAppCopy.liveShared : .livePrivate).text
            }
        case .noAppLeft(.removed): LiveAppCopy.goneRemoved.text
        case .noAppLeft(.waived): LiveAppCopy.goneWaived.text
        case .noAppLeft(.cancelled): LiveAppCopy.goneCancelled.text
        case .failedBeforeStart(let step, let cause): LiveAppWords.failure(step: step, stopCause: cause)
        case .failedAfterStart(let step, let cause): LiveAppWords.failure(step: step, cause: cause)
        case .unknown: LiveAppCopy.unknownStep.text
        }
    }

    /// Whether the headline says something went wrong.
    var isProblem: Bool {
        switch state {
        case .snapshotFailed, .buildNotPossible, .failedBeforeStart, .failedAfterStart: true
        case .live(let details): details.databaseFull
        case .waitingForReview, .working, .waitingForApproval, .noAppLeft, .unknown: false
        }
    }

    var digest: String? {
        if case .waitingForApproval(let digest) = state { return digest }
        return nil
    }

    var details: LiveAppDetails? {
        if case .live(let details) = state { return details }
        return nil
    }

    var address: URL? { details?.address }

    /// What the QR code holds: the app's address, when it is known.
    var qrText: String? { address?.absoluteString }

    /// The choices FR-181 gives each state. Share on, Share off, Make
    /// private and Remove app follow the server's choices. Recovering a
    /// missing approved build acts only on the task, even when an earlier
    /// deployment is still serving.
    var buttons: [LiveAppButton] {
        if case .failedAfterStart(_, .approvedImageUnavailable) = state {
            return bindings[.returnForRework] == nil ? [] : [.returnForRework]
        }
        var buttons = otherButtons
        if shareOffered { buttons.append(shared ? .shareOff : .shareOn) }
        if makePrivateOffered, !buttons.contains(.shareOff) { buttons.append(.makePrivate) }
        if renameOffered { buttons.append(.rename) }
        if removeOffered { buttons.append(.removeApp) }
        return buttons
    }

    private var otherButtons: [LiveAppButton] {
        switch state {
        case .waitingForReview, .noAppLeft, .unknown: return []
        case .snapshotFailed, .buildNotPossible, .failedAfterStart: return [.tryAgain, .waive]
        case .working(_, _, let started): return started ? [.waive] : []
        // The deploy holds for the owner's approval, which Waive cannot
        // answer: Stop does (FR-176, FR-181). Both answer the approval item,
        // which opens once the rules' checks of the deploy have finished.
        case .waitingForApproval: return approval == nil ? [] : [.approveDeploy, .stop]
        case .failedBeforeStart: return (offersReturnForRework ? [.returnForRework] : []) + [.waive]
        // Every live app has its receipt's address; with none, no Open or Copy.
        case .live(let details): return details.address == nil ? [] : [.open, .copyLink]
        }
    }
}

/// The card's words that are put together from its copy.
enum LiveAppWords {
    static func name(_ step: LiveAppStep) -> String {
        switch step {
        case .build: LiveAppCopy.stepBuild.text
        case .upload: LiveAppCopy.stepUpload.text
        case .database: LiveAppCopy.stepDatabase.text
        case .check: LiveAppCopy.stepCheck.text
        }
    }

    static func doing(_ step: LiveAppStep) -> String {
        switch step {
        case .build: LiveAppCopy.doingBuild.text
        case .upload: LiveAppCopy.doingUpload.text
        case .database: LiveAppCopy.doingDatabase.text
        case .check: LiveAppCopy.doingCheck.text
        }
    }

    private static func failed(_ step: LiveAppStep) -> String {
        switch step {
        case .build: LiveAppCopy.failBuild.text
        case .upload: LiveAppCopy.failUpload.text
        case .database: LiveAppCopy.failDatabase.text
        case .check: LiveAppCopy.failCheck.text
        }
    }

    private static func sentence(_ step: String, _ reason: LiveAppCopy?) -> String {
        guard let reason else { return LiveAppCopy.failureAlone.filled(["step": step]) }
        return LiveAppCopy.failureWithReason.filled(["step": step, "reason": reason.text])
    }

    /// "Couldn't put it online: the app didn't answer its health check within 2 minutes." (HA-16)
    static func failure(step: LiveAppStep, cause: DeployFailureCause?) -> String {
        let reason: LiveAppCopy? = switch cause {
        case .pushFailed?: .failPush
        case .healthCheckFailed?: .failHealthCheck
        case .hostingUnreachable?: .failHostingUnreachable
        case .receiptInvalid?: .failReceipt
        case .noHelperRunning?: .failNoHelper
        case .approvedImageUnavailable?: .failApprovedImageUnavailable
        case nil: nil
        }
        return sentence(failed(step), reason)
    }

    static func failure(step: LiveAppStep, stopCause: DeployStopCause?) -> String {
        let reason: LiveAppCopy? = switch stopCause {
        case .manifestInvalid?: .stopManifest
        case .buildFailed?: .stopBuildFailed
        case .snapshotChanged?: .stopSnapshotChanged
        case .pushGrantRefused?: .stopGrantRefused
        case nil: nil
        }
        return sentence(failed(step), reason)
    }

    static func snapshotFailure(_ cause: SnapshotFailureCause?) -> String {
        let reason: LiveAppCopy? = switch cause {
        case .noHelperRunning?: .snapshotNoHelper
        case .workReferenceNotAFolder?: .snapshotNotAFolder
        case .copyFailed?: .snapshotCopyFailed
        case nil: nil
        }
        return sentence(LiveAppCopy.snapshotFailure.text, reason)
    }

    /// What to start so that the build can run (FR-175, HA-16).
    static func buildUnavailable(_ cause: BuildUnavailableCause?) -> String {
        switch cause {
        case .dockerNotRunning?: LiveAppCopy.buildDockerNotRunning.text
        case .bundledImageToolsUnavailable?: LiveAppCopy.buildBundledToolsUnavailable.text
        case .dockerNotInstalled?: LiveAppCopy.buildDockerNotInstalled.text
        case .dockerUnsupported?: LiveAppCopy.buildDockerUnsupported.text
        case .noHelperRunning?: LiveAppCopy.buildNoHelper.text
        case nil: LiveAppCopy.buildUnknown.text
        }
    }

    /// "1 min 20 s", from 30 seconds on; nil before (HA-16).
    static func elapsed(seconds: Int) -> String? {
        guard seconds >= 30 else { return nil }
        if seconds < 60 { return LiveAppCopy.seconds.filled(["s": String(seconds)]) }
        if seconds < 3_600 {
            let (minutes, rest) = (seconds / 60, seconds % 60)
            return rest == 0
                ? LiveAppCopy.minutes.filled(["min": String(minutes)])
                : LiveAppCopy.minutesSeconds.filled(["min": String(minutes), "s": String(rest)])
        }
        let (hours, minutes) = (seconds / 3_600, (seconds % 3_600) / 60)
        return minutes == 0
            ? LiveAppCopy.hours.filled(["h": String(hours)])
            : LiveAppCopy.hoursMinutes.filled(["h": String(hours), "min": String(minutes)])
    }

    /// The change still being made, as the live app's headline (FR-187).
    static func changing(_ pending: LiveApp.Pending) -> String {
        switch pending {
        case .shareOn: LiveAppCopy.makingShared.text
        case .shareOff: LiveAppCopy.makingPrivate.text
        case .rename: LiveAppCopy.renaming.text
        case .remove: LiveAppCopy.removing.text
        }
    }

    static func label(_ button: LiveAppButton, shared: Bool) -> String {
        switch button {
        case .approveDeploy: LiveAppCopy.approveDeploy.text
        case .stop: LiveAppCopy.stop.text
        case .waive: LiveAppCopy.waive.text
        case .tryAgain: LiveAppCopy.tryAgain.text
        case .returnForRework: LiveAppCopy.returnForRework.text
        case .open: LiveAppCopy.open.text
        case .copyLink: (shared ? LiveAppCopy.copyLink : .copy).text
        case .shareOn, .shareOff: LiveAppCopy.share.text
        case .makePrivate: LiveAppCopy.makePrivate.text
        case .rename: LiveAppCopy.rename.text
        case .removeApp: LiveAppCopy.removeApp.text
        }
    }

    static func accessibilityLabel(_ button: LiveAppButton, shared: Bool) -> String {
        switch button {
        case .approveDeploy: LiveAppCopy.approveDeployHint.text
        case .stop: LiveAppCopy.stopHint.text
        case .waive: LiveAppCopy.waiveHint.text
        case .tryAgain: LiveAppCopy.tryAgainHint.text
        case .returnForRework: LiveAppCopy.returnForReworkHint.text
        case .open: LiveAppCopy.openHint.text
        case .copyLink: LiveAppCopy.copyHint.text
        case .shareOn, .shareOff: (shared ? LiveAppCopy.shareIsOn : .shareIsOff).text
        case .makePrivate: LiveAppCopy.makePrivateHint.text
        case .rename: LiveAppCopy.renameHint.text
        case .removeApp: LiveAppCopy.removeAppHint.text
        }
    }
}
