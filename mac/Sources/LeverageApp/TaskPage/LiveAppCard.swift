import Foundation
import LeverageKit

/// The four steps of putting an app online, as the Live app card's checklist
/// names them (FR-181, HA-16).
enum LiveAppStep: Int, CaseIterable, Comparable, Sendable {
    case build, upload, database, check

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Why Deploy a live app stopped before its start (FR-180). The helper's
/// cause is not in any owner read yet, so the card says what it can.
enum LiveAppStopReason: Equatable, Sendable {
    case cause(DeployStopCause)
    case byOwner
    case unknown
}

/// Why no app is left: the deploy was waived, or the app was taken down.
enum LiveAppGone: Equatable, Sendable {
    case waived, removed
}

/// What the card knows of a live app: from the hosting service when it
/// could be read with the Mac's hosted session, else nothing but that it is
/// online (a build without a hosted session never has an address).
struct LiveAppDetails: Equatable, Sendable {
    var address: URL?
    /// Share on or off; nil when the hosting service could not say.
    var shared: Bool?
    var databaseFull: Bool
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
    case failedBeforeStart(step: LiveAppStep, reason: LiveAppStopReason)
    case failedAfterStart(step: LiveAppStep, cause: DeployFailureCause?)
}

/// The card's buttons, in the order the card shows them.
enum LiveAppButton: CaseIterable, Hashable, Sendable {
    case approveDeploy, waive, tryAgain, returnForRework, open, copyLink, shareOn, shareOff, removeApp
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

    /// The card for `page`, or nil when the task has no Deploy a live app.
    /// `deployStep` is the hosting service's step of a running deploy; no
    /// owner read carries it yet, so the task page passes nil.
    static func make(page: TaskPage, app: HostedApp?, deployStep: HostedDeploy.Step? = nil) -> LiveAppCard? {
        guard let action = page.actions.first(where: { $0.kind == .deploy }) else { return nil }
        let holds = Set(page.holds.filter { $0.closedAt == nil }.map(\.reason))
        func cause(_ kind: NeedsYouItem) -> String? {
            page.inboxItems.first {
                $0.kind == kind && $0.state == .open && ($0.actionID == nil || $0.actionID == action.id)
            }?.facts["cause"]?.stringValue
        }
        let state: LiveAppState
        if holds.contains(.snapshotFailed) {
            state = .snapshotFailed(cause(.snapshotFailed).flatMap(SnapshotFailureCause.init(rawValue:)))
        } else if holds.contains(.buildUnavailable) {
            state = .buildNotPossible(cause(.buildUnavailable).flatMap(BuildUnavailableCause.init(rawValue:)))
        } else if holds.contains(.deployFailed) {
            let failure = cause(.deployFailed).flatMap(DeployFailureCause.init(rawValue:))
            state = .failedAfterStart(step: step(for: failure), cause: failure)
        } else {
            state = Self.state(of: action, in: page, app: app, deployStep: deployStep)
        }
        let rework = page.inboxItems.contains {
            $0.kind == .stoppedAction && $0.state == .open && $0.actionID == action.id
                && $0.choices.contains(.returnForRework)
        }
        return LiveAppCard(taskID: page.task.id, actionID: action.id, state: state, offersReturnForRework: rework)
    }

    private static func state(
        of action: OutwardAction, in page: TaskPage, app: HostedApp?, deployStep: HostedDeploy.Step?
    ) -> LiveAppState {
        func last(_ type: EventType) -> EventRecord? {
            page.events.last { $0.type == type && $0.subjectID == action.id }
        }
        switch action.state {
        case .contracted:
            return .waitingForReview
        case .awaitingBuild:
            return .working(step: .build, since: last(.actionBuildRequested)?.at, deployStarted: false)
        case .requested:
            return .waitingForApproval(digest: digest(of: action.id, in: page))
        case .approved:
            return .working(step: .upload, since: last(.actionApproved)?.at, deployStarted: false)
        case .started:
            let current = step(actionState: .started, deployStep: deployStep) ?? .upload
            return .working(step: current, since: last(.actionStarted)?.at, deployStarted: true)
        case .stopped:
            let stop = last(.actionStopped)
            let reason: LiveAppStopReason = stop?.actorKind == .owner ? .byOwner : .unknown
            let built = last(.actionImageRecorded) != nil
            return .failedBeforeStart(step: built ? .upload : .build, reason: reason)
        case .done, .waived, .revoked:
            // Remove app was chosen: Set app share and Remove app are refused
            // from then on, whatever a hosted read still says (FR-187).
            if last(.appRemoved) != nil { return .noAppLeft(.removed) }
            if action.state == .done {
                // Without a hosted read, the owner's last Share choice says
                // whether the app is shared.
                let shared = last(.appShareSet)?.payload["shared"]?.boolValue
                return liveOrGone(
                    app, otherwise: .live(LiveAppDetails(address: nil, shared: shared, databaseFull: false)))
            }
            // Waiving a later deploy leaves an earlier version live (FR-180).
            return liveOrGone(app, otherwise: .noAppLeft(.waived))
        }
    }

    private static func liveOrGone(_ app: HostedApp?, otherwise: LiveAppState) -> LiveAppState {
        switch app?.state {
        case .removed?, .removing?: .noAppLeft(.removed)
        case .live?:
            .live(LiveAppDetails(
                address: app.flatMap { URL(string: $0.address) }, shared: app?.shared,
                databaseFull: app?.databaseFull ?? false))
        case .reserved?, nil: otherwise
        }
    }

    /// The image digest the approval binds: the one Record image digest
    /// wrote for this action (FR-174, FR-176).
    static func digest(of actionID: UUID, in page: TaskPage) -> String? {
        page.events.last { $0.type == .actionImageRecorded && $0.subjectID == actionID }?
            .payload["image_digest"]?.stringValue
    }

    // MARK: the steps

    /// The current step of a deploy on its way. This one function decides
    /// it, so that a later read of the deploy's progress feeds it: until
    /// one exists, a started deploy stays at Upload to Leverage.
    static func step(actionState: ActionState, deployStep: HostedDeploy.Step?) -> LiveAppStep? {
        switch actionState {
        case .awaitingBuild: return .build
        case .approved: return .upload
        case .started:
            switch deployStep {
            case nil, .image?: return .upload
            case .database?, .function?: return .database
            case .migrate?, .healthCheck?, .switch?, .cleanup?, .receipt?: return .check
            }
        case .contracted, .requested, .stopped, .waived, .revoked, .done: return nil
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
        case .pushFailed?, .noHelperRunning?: .upload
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
        case .waitingForApproval: LiveAppCopy.waitingForApproval.text
        case .live(let details):
            if details.databaseFull {
                LiveAppCopy.databaseFull.text
            } else {
                switch details.shared {
                case true?: LiveAppCopy.liveShared.text
                case false?: LiveAppCopy.livePrivate.text
                case nil: LiveAppCopy.liveNoDetails.text
                }
            }
        case .noAppLeft(.removed): LiveAppCopy.goneRemoved.text
        case .noAppLeft(.waived): LiveAppCopy.goneWaived.text
        case .failedBeforeStart(let step, let reason): LiveAppWords.failure(step: step, reason: reason)
        case .failedAfterStart(let step, let cause): LiveAppWords.failure(step: step, cause: cause)
        }
    }

    /// Whether the headline says something went wrong.
    var isProblem: Bool {
        switch state {
        case .snapshotFailed, .buildNotPossible, .failedBeforeStart, .failedAfterStart: true
        case .live(let details): details.databaseFull
        case .waitingForReview, .working, .waitingForApproval, .noAppLeft: false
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

    /// The choices FR-181 gives each state.
    var buttons: [LiveAppButton] {
        switch state {
        case .waitingForReview, .noAppLeft: return []
        case .snapshotFailed, .buildNotPossible, .failedAfterStart: return [.tryAgain, .waive]
        case .working(_, _, let started): return started ? [.waive] : []
        case .waitingForApproval: return [.approveDeploy, .waive]
        case .failedBeforeStart: return (offersReturnForRework ? [.returnForRework] : []) + [.waive]
        case .live(let details):
            var buttons: [LiveAppButton] = details.address == nil ? [] : [.open, .copyLink]
            switch details.shared {
            case true?: buttons.append(.shareOff)
            case false?: buttons.append(.shareOn)
            case nil: break
            }
            return buttons + [.removeApp]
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
        case nil: nil
        }
        return sentence(failed(step), reason)
    }

    static func failure(step: LiveAppStep, reason: LiveAppStopReason) -> String {
        let copy: LiveAppCopy = switch reason {
        case .cause(.manifestInvalid): .stopManifest
        case .cause(.buildFailed): .stopBuildFailed
        case .cause(.snapshotChanged): .stopSnapshotChanged
        case .cause(.pushGrantRefused): .stopGrantRefused
        case .byOwner: .stopByOwner
        case .unknown: .stopUnknown
        }
        return sentence(failed(step), copy)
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
        case .dockerNotInstalled?: LiveAppCopy.buildDockerNotInstalled.text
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

    static func label(_ button: LiveAppButton, shared: Bool) -> String {
        switch button {
        case .approveDeploy: LiveAppCopy.approveDeploy.text
        case .waive: LiveAppCopy.waive.text
        case .tryAgain: LiveAppCopy.tryAgain.text
        case .returnForRework: LiveAppCopy.returnForRework.text
        case .open: LiveAppCopy.open.text
        case .copyLink: (shared ? LiveAppCopy.copyLink : .copy).text
        case .shareOn, .shareOff: LiveAppCopy.share.text
        case .removeApp: LiveAppCopy.removeApp.text
        }
    }

    static func accessibilityLabel(_ button: LiveAppButton, shared: Bool) -> String {
        switch button {
        case .approveDeploy: LiveAppCopy.approveDeployHint.text
        case .waive: LiveAppCopy.waiveHint.text
        case .tryAgain: LiveAppCopy.tryAgainHint.text
        case .returnForRework: LiveAppCopy.returnForReworkHint.text
        case .open: LiveAppCopy.openHint.text
        case .copyLink: LiveAppCopy.copyHint.text
        case .shareOn, .shareOff: (shared ? LiveAppCopy.shareIsOn : .shareIsOff).text
        case .removeApp: LiveAppCopy.removeAppHint.text
        }
    }
}
