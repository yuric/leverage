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
    private(set) var card: LiveAppCard?
    private(set) var isBusy = false
    /// Why the last button did not work.
    private(set) var failure: ShellCopy?
    /// Remove app waits for the owner's answer.
    private(set) var isConfirmingRemove = false

    /// Read again after a command worked: the task page sets it.
    @ObservationIgnored var onChanged: @MainActor () async -> Void
    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private let hosting: (any HostingAPI)?
    @ObservationIgnored private let copy: @MainActor (String) -> Void
    @ObservationIgnored private let openURL: @MainActor (URL) -> Void
    @ObservationIgnored private var page: TaskPage?
    @ObservationIgnored private var app: HostedApp?
    /// The key of each command sent, kept until the server has answered it.
    @ObservationIgnored private var keys: [String: IdempotencyKey] = [:]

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
        card = LiveAppCard.make(page: page, app: app)
        guard let live = page.liveApp, live.step == .live, let hosting else { return }
        do {
            app = try await hosting.readApp(workspaceID: live.workspaceID, taskID: page.task.id)
        } catch HostingError.unreachable {
            // Keep what was known: the hosting service may be waking.
        } catch {
            app = nil
        }
        guard self.page == page else { return }
        card = LiveAppCard.make(page: page, app: app)
    }

    /// Runs a button of the card the owner clicked: `shown`, which the
    /// button takes when it is clicked, or the card now. The request names
    /// what that card showed, so a read that arrives before it is sent
    /// cannot swap in the next image (FR-176). A button the card does not
    /// offer sends nothing.
    func perform(_ button: LiveAppButton, on shown: LiveAppCard? = nil) async {
        guard let card = shown ?? card, card.buttons.contains(button), !isBusy else { return }
        let action = card.actionID
        switch button {
        case .open:
            if let url = card.address { openURL(url) }
        case .copyLink:
            if let text = card.qrText { copy(text) }
        case .removeApp:
            isConfirmingRemove = true
        case .approveDeploy:
            // The server approves only the image this card shows (FR-176).
            guard let binding = card.approval else {
                failure = ShellCopy.sentence(for: LeverageClientError.refused(
                    Refusal(code: .invalidState, ruleID: nil, reason: nil)))
                return
            }
            let command = InboxSolutionCommand(.approveAction, id: action, binding: binding)
            await run("approve-\(action)-\(binding.itemID)") { try await self.api.submitSolution(command, key: $0) }
        case .stop:
            // The server stops only the image this card shows (FR-176).
            guard let binding = card.bindings[.stop] else {
                failure = ShellCopy.sentence(for: LeverageClientError.refused(
                    Refusal(code: .invalidState, ruleID: nil, reason: nil)))
                return
            }
            let command = InboxSolutionCommand(.stopAction, id: action, binding: binding)
            await run("stop-\(action)-\(binding.itemID)") { try await self.api.submitSolution(command, key: $0) }
        case .waive:
            if let binding = card.bindings[.waive] {
                await runBound(.waiveAction, id: action, binding, slot: "waive-\(action)")
            } else {
                await run("waive-\(action)") { try await self.api.waiveAction(actionID: action, key: $0) }
            }
        case .returnForRework:
            let task = card.taskID
            if let binding = card.bindings[.returnForRework] {
                await runBound(
                    .returnForRework, id: task, binding, fields: ["criterion_ids": .array([])], slot: "rework-\(task)")
            } else {
                await run("rework-\(task)") {
                    try await self.api.returnForRework(taskID: task, ReturnForReworkRequest(criterionIDs: []), key: $0)
                }
            }
        case .shareOn, .shareOff:
            let shared = button == .shareOn
            await run("share-\(action)-\(shared)") {
                try await self.api.setAppShare(actionID: action, shared: shared, key: $0)
            }
        case .tryAgain:
            switch card.state {
            case .snapshotFailed:
                let task = card.taskID
                if let binding = card.bindings[.tryAgain] {
                    await runBound(.retrySnapshot, id: task, binding, slot: "snapshot-\(task)")
                } else {
                    await run("snapshot-\(task)") { try await self.api.retrySnapshot(taskID: task, key: $0) }
                }
            case .buildNotPossible:
                if let binding = card.bindings[.tryAgain] {
                    await runBound(.retryBuild, id: action, binding, slot: "build-\(action)")
                } else {
                    await run("build-\(action)") { try await self.api.retryBuild(actionID: action, key: $0) }
                }
            default:
                if let binding = card.bindings[.tryAgain] {
                    await runBound(.retryDeploy, id: action, binding, slot: "deploy-\(action)")
                } else {
                    await run("deploy-\(action)") { try await self.api.retryDeploy(actionID: action, key: $0) }
                }
            }
        }
    }

    func dismissRemove() { isConfirmingRemove = false }

    /// Remove app, after the owner confirmed (FR-187).
    func confirmRemove() async {
        guard isConfirmingRemove else { return }
        isConfirmingRemove = false
        guard let card, card.buttons.contains(.removeApp) else { return }
        let action = card.actionID
        if let binding = card.bindings[.removeApp] {
            await runBound(.removeApp, id: action, binding, slot: "remove-\(action)")
        } else {
            await run("remove-\(action)") { try await self.api.removeApp(actionID: action, key: $0) }
        }
    }

    /// Runs a command that names the Needs you item it answers; the item
    /// is in the key's slot, so a later item gets a key of its own.
    private func runBound(
        _ operation: ContractOperation, id: UUID, _ binding: SolutionBinding,
        fields: [String: JSONValue] = [:], slot: String
    ) async {
        let command = InboxSolutionCommand(operation, id: id, fields: fields, binding: binding)
        await run("\(slot)-\(binding.itemID)") { try await self.api.submitSolution(command, key: $0) }
    }

    /// Runs one command: busy while it is out, its key kept until the
    /// server answered, its failure kept as a plain line.
    private func run(_ slot: String, _ send: (IdempotencyKey) async throws -> PlainOutcome) async {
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
