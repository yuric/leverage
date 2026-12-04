import Foundation
import LeverageKit
import Observation

/// The Live app card of one task page (FR-181, FR-187): the card made from
/// each read of the page's `live_app`, and the owner command of each button.
///
/// In the public build the hosted app is read with the Mac's hosted session
/// once the app is live, for one thing only: whether its database is full
/// (HA-12). The address and Share come from `live_app` in every build. A
/// read that cannot reach the hosting service keeps what was known; one that
/// says there is no app, or cannot be made, leaves the database not full.
@MainActor
@Observable
final class LiveAppCardModel {
    /// Remove app as the owner clicked it: the action, the Needs you item
    /// it answers and the card's revision, captured at the click, so the
    /// confirmation sends exactly that. Remove app's scope, one deploy or the
    /// whole app, is decided when it runs, so the revision lets the server
    /// refuse it once the deploy has moved on (FR-187).
    struct Removal: Equatable {
        let actionID: UUID
        let binding: SolutionBinding?
        let revision: Int?
    }

    /// Return for rework as the owner clicked it: the item it answers and
    /// the card's revision, captured at the click, and the criteria selector
    /// Needs you opens for the same choice, prefilled with the recommended
    /// criteria.
    struct Rework: Equatable {
        let taskID: UUID
        let binding: SolutionBinding?
        let revision: Int?
        var selection: ReworkSelection
    }

    private(set) var card: LiveAppCard?
    private(set) var isBusy = false
    /// Why the last button did not work.
    private(set) var failure: ShellCopy?
    /// The server's reason for refusing the last button, when it gave one
    /// (a card that changed since the click among others).
    private(set) var failureReason: String?

    /// The card's failure line: the server's reason, else the general line.
    var failureLine: String? { failureReason ?? failure?.text }
    /// Remove app waits for the owner's answer.
    private(set) var removal: Removal?
    /// Return for rework waits for the owner's criteria.
    var rework: Rework?

    var isConfirmingRemove: Bool { removal != nil }

    /// Read again after a command worked: the task page sets it.
    @ObservationIgnored var onChanged: @MainActor () async -> Void
    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private let hosting: (any HostingAPI)?
    @ObservationIgnored private let copy: @MainActor (String) -> Void
    @ObservationIgnored private let openURL: @MainActor (URL) -> Void
    @ObservationIgnored private var page: TaskPage?
    @ObservationIgnored private var app: HostedApp?
    /// The card revision `app` was read at: its sharing counts for that
    /// revision only, since a Share result recorded later is newer (FR-187).
    @ObservationIgnored private var appRevision: Int?
    /// Counts the reads `update` begins. An answer that arrives after a
    /// later read began is dropped whole: it neither replaces what is kept
    /// in `app` nor is shown.
    @ObservationIgnored private var reading = 0

    /// What a key is kept for: a command that answers a Needs you item,
    /// whole, as Needs you keys it, or a plain command whose name says its
    /// path and body. A key is never sent again with another body.
    private enum Slot: Hashable {
        case solution(InboxSolutionCommand)
        case plain(String)
    }

    /// The key of each command sent, kept until the server has answered it.
    @ObservationIgnored private var keys: [Slot: IdempotencyKey] = [:]

    init(
        api: any OwnerAPI, hosting: (any HostingAPI)?, copy: @escaping @MainActor (String) -> Void = { _ in },
        openURL: @escaping @MainActor (URL) -> Void = { _ in },
        onChanged: @escaping @MainActor () async -> Void = {}
    ) {
        self.api = api
        self.hosting = hosting
        self.copy = copy
        self.openURL = openURL
        self.onChanged = onChanged
    }

    /// Makes the card from a read of the task page, reading the hosted app
    /// first when the deploy can have made one.
    func update(page: TaskPage) async {
        self.page = page
        if let known = app, appRevision != page.liveApp?.revision {
            // The deploy has a newer event, a confirmed Share among them:
            // an earlier read no longer says who can open the app.
            app = HostedApp(
                appID: known.appID, name: known.name, address: known.address, state: known.state, shared: false,
                databaseFull: known.databaseFull, liveImageDigest: known.liveImageDigest, deployedAt: known.deployedAt)
        }
        show(LiveAppCard.make(page: page, app: app))
        reading += 1
        let mine = reading
        guard let live = page.liveApp, live.step == .live, let hosting else { return }
        let read: Result<HostedApp, any Error>
        do {
            read = .success(try await hosting.readApp(workspaceID: live.workspaceID, taskID: page.task.id))
        } catch {
            read = .failure(error)
        }
        // A later update began meanwhile: this answer is the older one.
        guard mine == reading else { return }
        switch read {
        case .success(let read):
            app = read
            appRevision = live.revision
        case .failure(HostingError.unreachable):
            // Keep what was known: the hosting service may be waking.
            break
        case .failure:
            app = nil
        }
        show(LiveAppCard.make(page: page, app: app))
    }

    /// Shows `card`, and closes a confirmation or selector whose button the
    /// card no longer offers, or offers for another action, item or revision.
    private func show(_ card: LiveAppCard?) {
        self.card = card
        if let removal, !offers(removal, on: card) { self.removal = nil }
        if let rework, !(card?.buttons.contains(.returnForRework) == true && card?.taskID == rework.taskID
            && card?.bindings[.returnForRework] == rework.binding && card?.revision == rework.revision) {
            self.rework = nil
        }
    }

    /// Whether `card` still offers the Remove app the owner clicked: the same
    /// action, item and revision. A deploy whose receipt arrived offers
    /// Remove app for the same action with no item, but for the whole app.
    private func offers(_ removal: Removal, on card: LiveAppCard?) -> Bool {
        card?.buttons.contains(.removeApp) == true && card?.actionID == removal.actionID
            && card?.bindings[.removeApp] == removal.binding && card?.revision == removal.revision
    }

    /// Runs a button of the card the owner clicked: `shown`, which the
    /// button takes when it is clicked, or the card now. Everything sent
    /// is taken from that card at the click, its revision included, so a
    /// read that arrives before it is sent cannot swap in the next image,
    /// item or state (FR-176, FR-187). A button the card does not offer
    /// sends nothing.
    func perform(_ button: LiveAppButton, on shown: LiveAppCard? = nil) async {
        guard let card = shown ?? card, card.buttons.contains(button), !isBusy else { return }
        let action = card.actionID
        let revision = card.revision
        // A plain command's key slot: its name, its id and the card's revision.
        func slot(_ name: String) -> Slot { .plain("\(name)-\(revision.map(String.init) ?? "none")") }
        switch button {
        case .open:
            if let url = card.address { openURL(url) }
        case .copyLink:
            if let text = card.qrText { copy(text) }
        case .removeApp:
            removal = Removal(actionID: action, binding: card.bindings[.removeApp], revision: revision)
        case .approveDeploy:
            // The server approves only the image this card shows (FR-176);
            // the card offers Approve deploy only with its approval item.
            guard let binding = card.approval else { return }
            await send(.approveAction, id: action, binding: binding, revision: revision)
        case .stop:
            // The server stops only the image this card shows (FR-176).
            guard let binding = card.bindings[.stop] else { return }
            await send(.stopAction, id: action, binding: binding, revision: revision)
        case .waive:
            if let binding = card.bindings[.waive] {
                await send(.waiveAction, id: action, binding: binding, revision: revision)
            } else {
                await run(slot("waive-\(action)")) {
                    try await self.api.waiveAction(actionID: action, liveAppRevision: revision, key: $0)
                }
            }
        case .returnForRework:
            let binding = card.bindings[.returnForRework]
            let selection = binding.flatMap { binding in page.map { ReworkSelection(page: $0, binding: binding) } }
                ?? ReworkSelection(criteria: page?.criteria.filter { $0.kind == .build } ?? [], selected: [])
            rework = Rework(taskID: card.taskID, binding: binding, revision: revision, selection: selection)
        case .shareOn, .shareOff, .makePrivate:
            let shared = button == .shareOn
            await run(slot("share-\(action)-\(shared)")) {
                try await self.api.setAppShare(actionID: action, shared: shared, liveAppRevision: revision, key: $0)
            }
        case .tryAgain:
            switch card.state {
            case .snapshotFailed:
                let task = card.taskID
                if let binding = card.bindings[.tryAgain] {
                    await send(.retrySnapshot, id: task, binding: binding, revision: revision)
                } else {
                    await run(slot("snapshot-\(task)")) {
                        try await self.api.retrySnapshot(taskID: task, liveAppRevision: revision, key: $0)
                    }
                }
            case .buildNotPossible:
                if let binding = card.bindings[.tryAgain] {
                    await send(.retryBuild, id: action, binding: binding, revision: revision)
                } else {
                    await run(slot("build-\(action)")) {
                        try await self.api.retryBuild(actionID: action, liveAppRevision: revision, key: $0)
                    }
                }
            default:
                if let binding = card.bindings[.tryAgain] {
                    await send(.retryDeploy, id: action, binding: binding, revision: revision)
                } else {
                    await run(slot("deploy-\(action)")) {
                        try await self.api.retryDeploy(actionID: action, liveAppRevision: revision, key: $0)
                    }
                }
            }
        }
    }

    func dismissRemove() { removal = nil }

    /// Remove app, after the owner confirmed the question now open (FR-187).
    func confirmRemove() async {
        guard let removal else { return }
        await confirmRemove(removal)
    }

    /// Remove app, after the owner confirmed `removal`: the action, item and
    /// revision captured at the click, which the dialog hands its button, so
    /// the confirmation sends them though the dialog's dismissal has already
    /// cleared the open question. It sends nothing once the card no longer
    /// offers that Remove app (FR-187).
    func confirmRemove(_ removal: Removal) async {
        guard !isBusy, offers(removal, on: card) else { return }
        if self.removal == removal { self.removal = nil }
        let action = removal.actionID
        let revision = removal.revision
        if let binding = removal.binding {
            await send(.removeApp, id: action, binding: binding, revision: revision)
        } else {
            await run(.plain("remove-\(action)-\(revision.map(String.init) ?? "none")")) {
                try await self.api.removeApp(actionID: action, liveAppRevision: revision, key: $0)
            }
        }
    }

    func dismissRework() { rework = nil }

    /// Return for rework with the criteria the owner confirmed, for the
    /// item and revision captured at the click.
    func confirmRework() async {
        guard let rework, !isBusy else { return }
        self.rework = nil
        let task = rework.taskID
        let revision = rework.revision
        if let binding = rework.binding {
            await send(
                .returnForRework, id: task, fields: ["criterion_ids": rework.selection.criterionIDs], binding: binding,
                revision: revision)
        } else {
            let criteria = rework.selection.selectedIDs
            await run(.plain("rework-\(task)-\(criteria)-\(revision.map(String.init) ?? "none")")) {
                try await self.api.returnForRework(
                    taskID: task, ReturnForReworkRequest(criterionIDs: criteria, liveAppRevision: revision), key: $0)
            }
        }
    }

    /// Sends a command that names the Needs you item it answers, with the
    /// card's revision among its fields, keyed by the whole command: a later
    /// revision or another body gets a key of its own.
    private func send(
        _ operation: ContractOperation, id: UUID, fields: [String: JSONValue] = [:], binding: SolutionBinding,
        revision: Int?
    ) async {
        var fields = fields
        fields["live_app_revision"] = revision.map { .number(Double($0)) }
        let command = InboxSolutionCommand(operation, id: id, fields: fields, binding: binding)
        await run(.solution(command)) { try await self.api.submitSolution(command, key: $0) }
    }

    /// Runs one command: busy while it is out, its key kept until the
    /// server answered, its failure kept as a plain line.
    private func run(_ slot: Slot, _ send: (IdempotencyKey) async throws -> PlainOutcome) async {
        let key = keys[slot] ?? IdempotencyKey()
        keys[slot] = key
        isBusy = true
        failure = nil
        failureReason = nil
        do {
            // A command that waits for its checks is accepted; the read shows where it stands.
            try await send(key).acceptedWhilePending()
            keys[slot] = nil
            isBusy = false
            await onChanged()
        } catch {
            if !IdempotencyKey.isKept(after: error) { keys[slot] = nil }
            failure = ShellCopy.sentence(for: error)
            if case LeverageClientError.refused(let refusal) = error, let reason = refusal.reason, !reason.isEmpty {
                failureReason = reason
            }
            isBusy = false
        }
    }
}
