import Foundation
import LeverageKit
import LeverageTestSupport

@testable import LeverageApp

/// A hosting service in memory for the Live app card: it answers Read a
/// task's app with what the test sets, and counts the reads.
final class FakeHosting: HostingAPI, @unchecked Sendable {
    let answer: Locked<Result<HostedApp, HostingError>>
    let reads = Locked<[(UUID, UUID)]>([])

    init(_ answer: Result<HostedApp, HostingError> = .failure(.refused(status: 404, code: "not_found"))) {
        self.answer = Locked(answer)
    }

    /// When set, a read takes its answer and then waits here before it
    /// gives it: a read that answers late.
    let hold = Locked<(@Sendable () async -> Void)?>(nil)

    func readApp(workspaceID: UUID, taskID: UUID) async throws -> HostedApp {
        reads.update { $0.append((workspaceID, taskID)) }
        let answer = self.answer.value
        if let wait = hold.value { await wait() }
        return try answer.get()
    }

    func requestPushGrant(_ body: PushGrantRequest) async throws -> PushGrant { throw HostingError.notConfigured }
    func startDeploy(grantID: String, imageDigest: String) async throws -> HostedDeploy {
        throw HostingError.notConfigured
    }
    func readDeploy(_ deployID: String) async throws -> HostedDeploy { throw HostingError.notConfigured }
    func setShare(workspaceID: UUID, taskID: UUID, actionID: UUID, shared: Bool, sequence: Int?) async throws
        -> HostedApp {
        throw HostingError.notConfigured
    }
    func removeApp(workspaceID: UUID, taskID: UUID, actionID: UUID, grantID: String?) async throws
        -> HostedRemoval {
        throw HostingError.notConfigured
    }
    func renameApp(workspaceID: UUID, taskID: UUID, actionID: UUID, prefix: String, sequence: Int) async throws
        -> HostedApp {
        throw HostingError.notConfigured
    }
}

/// Made-up values the Live app card's tests share: one task with Deploy a
/// live app, and the reads that put the card in each of its states. The
/// card follows the task page's `live_app` (FR-181).
enum LiveAppFixtures {
    static let taskID = UUID(uuidString: "d1d1d1d1-1111-4111-8111-d1d1d1d1d1d1")!
    static let actionID = UUID(uuidString: "d2d2d2d2-2222-4222-8222-d2d2d2d2d2d2")!
    static let workspaceID = UUID(uuidString: "d3d3d3d3-3333-4333-8333-d3d3d3d3d3d3")!
    static let criterionID = UUID(uuidString: "d4d4d4d4-4444-4444-8444-d4d4d4d4d4d4")!
    /// The workspace the events say, which the card must not use.
    static let eventsWorkspaceID = UUID(uuidString: "d5d5d5d5-5555-4555-8555-d5d5d5d5d5d5")!
    static let digest = "5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e"
    static let address = "https://pocket-to-do-7k2q.apps.example"
    static let title = "Pocket to-do"
    /// The moment every event of the fixtures counts from.
    static let start = Date(timeIntervalSince1970: 1_780_000_000)

    static func action(_ state: ActionState, kind: ActionKind = .deploy) -> OutwardAction {
        OutwardAction(
            id: actionID, taskID: taskID, kind: kind, description: "Deploy a live app", state: state,
            approvedByKind: state == .approved || state == .started || state == .done ? .owner : nil, position: 1)
    }

    static func event(
        _ type: EventType, seq: Int, at seconds: Double = 0, actorKind: ActorKind = .app,
        subjectKind: EventSubjectKind? = .action, subject: UUID? = actionID, payload: [String: JSONValue] = [:]
    ) -> EventRecord {
        EventRecord(
            id: UUID(), workspaceID: eventsWorkspaceID, seq: seq, at: start.addingTimeInterval(seconds), type: type,
            actorKind: actorKind, taskID: taskID, subjectKind: subjectKind, subjectID: subject, payload: payload)
    }

    static func hold(_ reason: HoldReason) -> Hold {
        Hold(id: UUID(), taskID: taskID, reason: reason, openedAt: start)
    }

    static func item(_ kind: NeedsYouItem, cause: String?, choices: [InboxChoice]) -> InboxItem {
        var facts: [String: JSONValue] = ["action_id": .string(actionID.contractString)]
        if let cause { facts["cause"] = .string(cause) }
        return InboxItem(
            id: UUID(), kind: kind, aboutKind: .task, aboutID: taskID, choices: choices, facts: facts,
            openedAt: start, openedSeq: 9)
    }

    /// An open Needs you item the server offers `choices` on, at revision 1.
    static func held(_ kind: NeedsYouItem, choices: [InboxChoice], cause: String? = nil) -> InboxItem {
        var held = item(kind, cause: cause, choices: choices)
        held.revision = 1
        held.solutions = choices.map { InboxSolution(choice: $0, text: $0.rawValue) }
        return held
    }

    /// The revision of every fixture's `live_app` unless a test says another.
    static let revision = 7

    static func liveApp(
        _ step: LiveApp.Step, helperStep: HostedRequestProgress.Step? = nil, cause: String? = nil,
        address: String? = nil, shared: Bool = false, pending: LiveApp.Pending? = nil, awaitingChangeAcknowledgment: Bool = false,
        shareOffered: Bool = false, removeOffered: Bool = false, revision: Int? = revision,
        shareUnconfirmed: Bool = false, makePrivateOffered: Bool = false, renameOffered: Bool = false
    ) -> LiveApp {
        LiveApp(
            actionID: actionID, workspaceID: workspaceID, step: step, helperStep: helperStep, cause: cause,
            address: address, shared: shared, shareUnconfirmed: shareUnconfirmed, pending: pending,
            awaitingChangeAcknowledgment: awaitingChangeAcknowledgment,
            shareOffered: shareOffered, makePrivateOffered: makePrivateOffered,
            removeOffered: removeOffered, revision: revision, renameOffered: renameOffered)
    }

    static let criterion = Criterion(
        id: criterionID, taskID: taskID, position: 1, text: "It saves a to-do", kind: .build, state: .passed)

    static func page(
        _ liveApp: LiveApp?, action: OutwardAction? = action(.contracted), state: TaskState = .finishing,
        holds: [Hold] = [], items: [InboxItem] = [], events: [EventRecord] = [], started: Bool = false,
        criteria: [Criterion] = [criterion]
    ) -> TaskPage {
        let created = event(.taskCreated, seq: 1, actorKind: .owner, subjectKind: nil, subject: nil)
        return TaskPage(
            task: TaskSummary(id: taskID, title: title, details: "A to-do list for a phone", state: state),
            criteria: criteria,
            actions: action.map { [$0] } ?? [], holds: holds, inboxItems: items, events: [created] + events,
            reviewerSeatExists: true, asOfSeq: 20, anyActionStarted: started, liveApp: liveApp)
    }

    static func app(
        _ state: HostedApp.State = .live, shared: Bool = false, databaseFull: Bool = false,
        address: String = address, name: String = "pocket-to-do-7k2q"
    ) -> HostedApp {
        HostedApp(
            appID: "k7q2m4x9a3bd", name: name, address: address, state: state, shared: shared,
            databaseFull: databaseFull, liveImageDigest: digest, deployedAt: "2026-12-01T10:15:30.250Z")
    }

    // The pages of each step.

    static var notStarted: TaskPage { page(liveApp(.notStarted), state: .working) }
    static var snapshot: TaskPage { page(liveApp(.snapshot), state: .inReview) }

    static func snapshotFailed(_ cause: SnapshotFailureCause?) -> TaskPage {
        page(liveApp(.failed, cause: cause?.rawValue), state: .inReview, holds: [hold(.snapshotFailed)],
            items: [held(.snapshotFailed, choices: [.tryAgain, .waive, .openTask])])
    }

    static func buildUnavailable(_ cause: BuildUnavailableCause?) -> TaskPage {
        page(
            liveApp(.failed, cause: cause?.rawValue), action: action(.awaitingBuild),
            holds: [hold(.buildUnavailable)],
            items: [held(.buildUnavailable, choices: [.tryAgain, .waive, .openTask])],
            events: [event(.actionBuildRequested, seq: 5)])
    }

    static var building: TaskPage {
        page(liveApp(.build), action: action(.awaitingBuild), events: [event(.actionBuildRequested, seq: 5, at: 0)])
    }

    /// The deploy's open approval item, at revision 2.
    static let approvalItem: InboxItem = {
        var approval = LiveAppFixtures.item(.approval, cause: nil, choices: [.approve, .stop])
        approval.revision = 2
        return approval
    }()

    static var waitingForApproval: TaskPage {
        page(
            liveApp(.waitingForApproval), action: action(.requested), holds: [hold(.ownerApproval)],
            items: [approvalItem],
            events: [
                event(.actionBuildRequested, seq: 5),
                event(.actionImageRecorded, seq: 6, at: 40, payload: [
                    "image_digest": .string(digest), "snapshot_hash": .string(String(repeating: "a", count: 64)),
                ]),
                event(.actionRequested, seq: 7, at: 41),
            ])
    }

    /// The digest of the image built after rework and an edit.
    static let nextDigest = String(repeating: "1", count: 64)

    /// The next image's open approval item, at revision 1.
    static let nextApprovalItem: InboxItem = {
        var approval = LiveAppFixtures.item(.approval, cause: nil, choices: [.approve, .stop])
        approval.revision = 1
        return approval
    }()

    /// The same deploy waiting for the owner's approval of the next image.
    static var waitingForNextApproval: TaskPage {
        page(
            liveApp(.waitingForApproval), action: action(.requested), holds: [hold(.ownerApproval)],
            items: [nextApprovalItem],
            events: Array(waitingForApproval.events.dropFirst()) + [
                event(.actionImageRecorded, seq: 12, at: 90, payload: [
                    "image_digest": .string(nextDigest), "snapshot_hash": .string(String(repeating: "b", count: 64)),
                ]),
                event(.actionRequested, seq: 13, at: 91),
            ])
    }

    static var uploading: TaskPage {
        page(liveApp(.uploading), action: action(.approved), events: [
            event(.actionImageRecorded, seq: 6, payload: ["image_digest": .string(digest)]),
            event(.actionApproved, seq: 8, at: 100, actorKind: .owner, payload: ["image_digest": .string(digest)]),
        ])
    }

    static func deploying(_ helperStep: HostedRequestProgress.Step?) -> TaskPage {
        page(liveApp(.deploying, helperStep: helperStep), action: action(.started), events: [
            event(.actionApproved, seq: 8, at: 100, actorKind: .owner, payload: ["image_digest": .string(digest)]),
            event(.actionStarted, seq: 9, at: 110),
        ], started: true)
    }

    /// `removeOffered` is what the server says: true after a receipt that failed its check.
    static func deployFailed(
        _ cause: DeployFailureCause?, pending: LiveApp.Pending? = nil, removeOffered: Bool? = nil
    ) -> TaskPage {
        let remove = removeOffered ?? (cause == .receiptInvalid && pending == nil)
        return page(
            liveApp(.failed, cause: cause?.rawValue, pending: pending, removeOffered: remove), action: action(.started),
            holds: [hold(.deployFailed)],
            items: [held(.deployFailed, choices: [.tryAgain, .waive, .openTask])],
            events: [event(.actionStarted, seq: 9, at: 110)], started: true)
    }

    static func missingApprovedImage(offersRework: Bool = true, removeOffered: Bool = false) -> TaskPage {
        let cause = DeployFailureCause.approvedImageUnavailable.rawValue
        var item = held(.deployFailed, choices: [.returnForRework, .other], cause: cause)
        if !offersRework { item.solutions?.removeAll { $0.choice == .returnForRework } }
        return page(
            liveApp(.failed, cause: cause, removeOffered: removeOffered), action: action(.started),
            holds: [hold(.deployFailed)],
            items: [item], events: [event(.actionStarted, seq: 9)], started: true)
    }

    static func stopped(_ cause: DeployStopCause?, rework: Bool = true) -> TaskPage {
        let choices: [InboxChoice] = rework ? [.waive, .returnForRework, .cancel] : [.waive, .cancel]
        return page(
            liveApp(.failed, cause: cause?.rawValue), action: action(.stopped), holds: [hold(.actionStopped)],
            items: [held(.stoppedAction, choices: choices)],
            events: [event(.actionStopped, seq: 9)])
    }

    /// The server offers Share and Remove app on a live app with no change pending,
    /// unless a test says what the server said.
    static func live(
        address: String? = address, shared: Bool = false, pending: LiveApp.Pending? = nil, awaitingChangeAcknowledgment: Bool = false,
        shareOffered: Bool? = nil, removeOffered: Bool? = nil,
        shareUnconfirmed: Bool = false, makePrivateOffered: Bool = false, renameOffered: Bool = false,
        liveRevision: Int? = revision, state: TaskState = .done
    ) -> TaskPage {
        page(
            liveApp(
                .live, address: address, shared: shared, pending: pending, awaitingChangeAcknowledgment: awaitingChangeAcknowledgment,
                shareOffered: shareOffered ?? (pending == nil), removeOffered: removeOffered ?? (pending == nil),
                revision: liveRevision, shareUnconfirmed: shareUnconfirmed, makePrivateOffered: makePrivateOffered,
                renameOffered: renameOffered && pending == nil),
            action: action(.done), state: state,
            events: [event(.actionReportedDone, seq: 10, at: 200)], started: true)
    }

    static var removed: TaskPage {
        page(liveApp(.removed, address: address), action: action(.done), state: .done)
    }

    static var waived: TaskPage { page(liveApp(.waived), action: action(.waived), state: .done) }
    static var cancelled: TaskPage { page(liveApp(.cancelled), action: action(.revoked), state: .cancelled) }

    /// A teardown after Waive or Cancel that failed: the server offers Remove app.
    static var waivedTeardownFailed: TaskPage {
        page(
            liveApp(.waived, removeOffered: true), action: action(.waived), state: .done,
            items: [held(.appChangeFailed, choices: [.tryAgain, .openTask, .other])])
    }

    static var cancelledTeardownFailed: TaskPage {
        page(
            liveApp(.cancelled, removeOffered: true), action: action(.revoked), state: .cancelled,
            items: [held(.appChangeFailed, choices: [.tryAgain, .openTask, .other])])
    }
    static var unknown: TaskPage { page(liveApp(.unknown("moving_house")), action: action(.started)) }
}
