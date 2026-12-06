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

    /// Rename as the owner clicked it: the action, the card's revision and
    /// the address the app has, captured at the click, so the confirmation
    /// sends exactly that (FR-205).
    struct Renaming: Equatable {
        let actionID: UUID
        let revision: Int?
        let current: URL?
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
    /// Rename waits for the owner's prefix (FR-205).
    private(set) var renaming: Renaming?
    /// The prefix the owner is typing for Rename.
    var renamePrefix = ""

    var isConfirmingRemove: Bool { removal != nil }

    /// Why the typed prefix cannot be sent yet, in a plain line (HA-28); nil when it can.
    var renameProblem: String? {
        guard let problem = AppNamePrefix.problem(renamePrefix) else { return nil }
        return switch problem {
        case .empty: LiveAppCopy.renameEmpty.text
        case .tooLong: LiveAppCopy.renameTooLong.text
        case .badCharacters: LiveAppCopy.renameBadCharacters.text
        case .badEnds: LiveAppCopy.renameBadEnds.text
        case .doubleHyphen: LiveAppCopy.renameDoubleHyphen.text
        case .blockedWord: LiveAppCopy.renameBlocked.text
        }
    }

    /// The address the typed prefix gives, with four characters still to come (FR-205).
    var renamePreview: String? {
        guard let renaming else { return nil }
        return AppNamePrefix.preview(
            prefix: renamePrefix.isEmpty ? "name" : renamePrefix, current: renaming.current)
    }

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
    /// The (card revision, address read) pairs the helper was already asked
    /// to read the app's name for: each is asked once (FR-205, HA-28). A
    /// change of the app withdraws the server's unfinished read, and a
    /// change that fails leaves the revision as it was, so the pairs are
    /// forgotten when the card sees a change being made, or the server
    /// waiting for the helper's word on one the timer ended, or sends a
    /// command that may ask for one: the read is asked for again once none is.
    @ObservationIgnored private var askedName: Set<String> = []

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
        if let live = page.liveApp, live.pending != nil || live.awaitingChangeAcknowledgment { askedName.removeAll() }
        if let known = app, appRevision != page.liveApp?.revision {
            // The deploy has a newer event, a confirmed Share among them:
            // an earlier read no longer says who can open the app.
            // Its address is the one the page records now, not the one read then.
            app = HostedApp(
                appID: known.appID, name: known.name, address: page.liveApp?.address ?? known.address, state: known.state, shared: false,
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
        await askForName(live: live)
    }

    /// When the hosting service's read gives an address other than the one
    /// recorded, asks the helper once to read the app's name, so the server
    /// records it (FR-205, HA-28). Not while a change is being made, or the
    /// server waits for the helper's word on one the timer ended, since it
    /// refuses the read then. Housekeeping: a refusal or failure shows
    /// nothing and is not asked again for the same revision and address.
    private func askForName(live: LiveApp) async {
        guard live.pending == nil, !live.awaitingChangeAcknowledgment, let revision = live.revision,
              let read = LiveAppCard.hostedAddress(of: live, app: app),
              askedName.insert("\(revision)|\(read.absoluteString)").inserted else { return }
        do {
            try await api.readAppName(actionID: live.actionID, liveAppRevision: revision, key: IdempotencyKey())
                .acceptedWhilePending()
        } catch {
            return
        }
        await onChanged()
    }

    /// Shows `card`, and closes a confirmation or selector whose button the
    /// card no longer offers, or offers for another action, item or revision.
    private func show(_ card: LiveAppCard?) {
        self.card = card
        if let removal, !offers(removal, on: card) { self.removal = nil }
        if let renaming, !offers(renaming, on: card) { self.renaming = nil }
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

    /// Whether `card` still offers the Rename the owner clicked: the same
    /// action and revision (FR-205).
    private func offers(_ renaming: Renaming, on card: LiveAppCard?) -> Bool {
        card?.buttons.contains(.rename) == true && card?.actionID == renaming.actionID
            && card?.revision == renaming.revision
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
        case .rename:
            renamePrefix = ""
            renaming = Renaming(actionID: action, revision: revision, current: card.address)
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

    func dismissRename() { renaming = nil }

    /// Rename app with the prefix the owner typed, once it is allowed, for
    /// the action and revision captured at the click. It sends nothing once
    /// the card no longer offers that Rename (FR-205).
    func confirmRename() async {
        guard let renaming, !isBusy, AppNamePrefix.problem(renamePrefix) == nil,
              offers(renaming, on: card) else { return }
        self.renaming = nil
        let action = renaming.actionID
        let revision = renaming.revision
        let prefix = renamePrefix
        await run(.plain("rename-\(action)-\(prefix)-\(revision.map(String.init) ?? "none")")) {
            try await self.api.renameApp(actionID: action, prefix: prefix, liveAppRevision: revision, key: $0)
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
            // The command (a Share, Rename, Remove app or Waive among them)
            // may have queued a change, which withdraws an unfinished name read.
            askedName.removeAll()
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
