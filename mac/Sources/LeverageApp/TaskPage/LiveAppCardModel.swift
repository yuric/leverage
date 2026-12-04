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
    /// Remove app as the owner clicked it: the action and the Needs you
    /// item it answers, captured at the click, so the confirmation sends
    /// exactly that (FR-187).
    struct Removal: Equatable {
        let actionID: UUID
        let binding: SolutionBinding?
    }

    /// Return for rework as the owner clicked it: the item it answers,
    /// captured at the click, and the criteria selector Needs you opens
    /// for the same choice, prefilled with the recommended criteria.
    struct Rework: Equatable {
        let taskID: UUID
        let binding: SolutionBinding?
        var selection: ReworkSelection
    }

    private(set) var card: LiveAppCard?
    private(set) var isBusy = false
    /// Why the last button did not work.
    private(set) var failure: ShellCopy?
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
        show(LiveAppCard.make(page: page, app: app))
        guard let live = page.liveApp, live.step == .live, let hosting else { return }
        do {
            app = try await hosting.readApp(workspaceID: live.workspaceID, taskID: page.task.id)
        } catch HostingError.unreachable {
            // Keep what was known: the hosting service may be waking.
        } catch {
            app = nil
        }
        guard self.page == page else { return }
        show(LiveAppCard.make(page: page, app: app))
    }

    /// Shows `card`, and closes a confirmation or selector whose button the
    /// card no longer offers, or offers for another action or item.
    private func show(_ card: LiveAppCard?) {
        self.card = card
        if let removal, !(card?.buttons.contains(.removeApp) == true && card?.actionID == removal.actionID
            && card?.bindings[.removeApp] == removal.binding) {
            self.removal = nil
        }
        if let rework, !(card?.buttons.contains(.returnForRework) == true && card?.taskID == rework.taskID
            && card?.bindings[.returnForRework] == rework.binding) {
            self.rework = nil
        }
    }

    /// Runs a button of the card the owner clicked: `shown`, which the
    /// button takes when it is clicked, or the card now. Everything sent
    /// is taken from that card at the click, so a read that arrives before
    /// it is sent cannot swap in the next image or item (FR-176). A button
    /// the card does not offer sends nothing.
    func perform(_ button: LiveAppButton, on shown: LiveAppCard? = nil) async {
        guard let card = shown ?? card, card.buttons.contains(button), !isBusy else { return }
        let action = card.actionID
        switch button {
        case .open:
            if let url = card.address { openURL(url) }
        case .copyLink:
            if let text = card.qrText { copy(text) }
        case .removeApp:
            removal = Removal(actionID: action, binding: card.bindings[.removeApp])
        case .approveDeploy:
            // The server approves only the image this card shows (FR-176);
            // the card offers Approve deploy only with its approval item.
            guard let binding = card.approval else { return }
            await send(InboxSolutionCommand(.approveAction, id: action, binding: binding))
        case .stop:
            // The server stops only the image this card shows (FR-176).
            guard let binding = card.bindings[.stop] else { return }
            await send(InboxSolutionCommand(.stopAction, id: action, binding: binding))
        case .waive:
            if let binding = card.bindings[.waive] {
                await send(InboxSolutionCommand(.waiveAction, id: action, binding: binding))
            } else {
                await run(.plain("waive-\(action)")) { try await self.api.waiveAction(actionID: action, key: $0) }
            }
        case .returnForRework:
            let binding = card.bindings[.returnForRework]
            let selection = binding.flatMap { binding in page.map { ReworkSelection(page: $0, binding: binding) } }
                ?? ReworkSelection(criteria: page?.criteria.filter { $0.kind == .build } ?? [], selected: [])
            rework = Rework(taskID: card.taskID, binding: binding, selection: selection)
        case .shareOn, .shareOff:
            let shared = button == .shareOn
            await run(.plain("share-\(action)-\(shared)")) {
                try await self.api.setAppShare(actionID: action, shared: shared, key: $0)
            }
        case .tryAgain:
            switch card.state {
            case .snapshotFailed:
                let task = card.taskID
                if let binding = card.bindings[.tryAgain] {
                    await send(InboxSolutionCommand(.retrySnapshot, id: task, binding: binding))
                } else {
                    await run(.plain("snapshot-\(task)")) { try await self.api.retrySnapshot(taskID: task, key: $0) }
                }
            case .buildNotPossible:
                if let binding = card.bindings[.tryAgain] {
                    await send(InboxSolutionCommand(.retryBuild, id: action, binding: binding))
                } else {
                    await run(.plain("build-\(action)")) { try await self.api.retryBuild(actionID: action, key: $0) }
                }
            default:
                if let binding = card.bindings[.tryAgain] {
                    await send(InboxSolutionCommand(.retryDeploy, id: action, binding: binding))
                } else {
                    await run(.plain("deploy-\(action)")) { try await self.api.retryDeploy(actionID: action, key: $0) }
                }
            }
        }
    }

    func dismissRemove() { removal = nil }

    /// Remove app, after the owner confirmed (FR-187): the action and item
    /// captured at the click.
    func confirmRemove() async {
        guard let removal, !isBusy else { return }
        self.removal = nil
        let action = removal.actionID
        if let binding = removal.binding {
            await send(InboxSolutionCommand(.removeApp, id: action, binding: binding))
        } else {
            await run(.plain("remove-\(action)")) { try await self.api.removeApp(actionID: action, key: $0) }
        }
    }

    func dismissRework() { rework = nil }

    /// Return for rework with the criteria the owner confirmed, for the
    /// item captured at the click.
    func confirmRework() async {
        guard let rework, !isBusy else { return }
        self.rework = nil
        let task = rework.taskID
        if let binding = rework.binding {
            await send(InboxSolutionCommand(
                .returnForRework, id: task, fields: ["criterion_ids": rework.selection.criterionIDs], binding: binding))
        } else {
            let criteria = rework.selection.selectedIDs
            await run(.plain("rework-\(task)-\(criteria)")) {
                try await self.api.returnForRework(taskID: task, ReturnForReworkRequest(criterionIDs: criteria), key: $0)
            }
        }
    }

    /// Sends a command that names the Needs you item it answers, keyed by
    /// the whole command: a later revision or another body gets a key of its own.
    private func send(_ command: InboxSolutionCommand) async {
        await run(.solution(command)) { try await self.api.submitSolution(command, key: $0) }
    }

    /// Runs one command: busy while it is out, its key kept until the
    /// server answered, its failure kept as a plain line.
    private func run(_ slot: Slot, _ send: (IdempotencyKey) async throws -> PlainOutcome) async {
        let key = keys[slot] ?? IdempotencyKey()
        keys[slot] = key
        isBusy = true
        failure = nil
        do {
            // A command that waits for its checks is accepted; the read shows where it stands.
            try await send(key).acceptedWhilePending()
            keys[slot] = nil
            isBusy = false
            await onChanged()
        } catch {
            if !IdempotencyKey.isKept(after: error) { keys[slot] = nil }
            failure = ShellCopy.sentence(for: error)
            isBusy = false
        }
    }
}
