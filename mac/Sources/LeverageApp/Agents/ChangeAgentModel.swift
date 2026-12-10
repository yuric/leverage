import Foundation
import LeverageKit
import Observation

/// The Change sheet of an agent (HM-51, HE-27): its name, strength, on or
/// off, and permissions, plus the login, model and effort for a Native agent.
///
/// Only the fields the owner changed are sent. A model or effort the owner
/// emptied is sent as null, which is the tool's own default. A new login must
/// be one already added; it takes its provider with it, so the model and
/// effort, which belonged to the old tool, are emptied when the provider
/// changes. The change applies the next time the agent starts a run.
///
/// The same change sent again after the network failed goes under the same
/// key; a changed form gets a new one.
@MainActor
@Observable
final class ChangeAgentModel {
    enum Phase: Equatable, Sendable {
        case editing
        case saving
        case done
    }

    var name: String {
        didSet { if name != oldValue { nameLine = nil } }
    }
    var modelName: String {
        didSet {
            guard modelName != oldValue else { return }
            if !effortChoices.contains(where: { $0.value == effort && $0.enabled }) { effort = "" }
        }
    }
    var effort: String
    var credentialID: UUID? {
        didSet {
            guard offersLogin, credentialID != oldValue else { return }
            // A token's seat runs the token's model (ADR 0024 item 7).
            if let model = allCredentials.first(where: { $0.id == credentialID })?.tokenModel {
                modelName = model
                effort = ""
                return
            }
            guard provider(of: credentialID) != provider(of: oldValue) else { return }
            modelName = ""
            effort = ""
        }
    }
    var strengthRank: Int
    var enabled: Bool
    var permissions: SeatPermissions
    /// Add outward actions (FR-211), as the seat has it now.
    var mayAddActions: Bool
    /// Whether the roster read said the server's switch is on: only then is
    /// the toggle shown and a change sent (FR-210).
    let offersAddActions: Bool
    /// The board read, prefilled from the seat; shown only while offered (FR-213).
    var boardRead: BoardReadPermission
    let boardReadOffered: Bool
    /// The workspace's projects, read by `load()` while the board read is offered.
    private(set) var boardProjects: [Project] = []
    /// Manage agents as the seat has it now, to change its limits or turn it off (FR-207).
    var manage: ManageAgentsDraft
    /// Whether the server's agent management kill switch is on, as it is by
    /// default; the form offers Manage agents, and the request carries it,
    /// only then.
    let offersManageAgents: Bool

    private(set) var phase: Phase = .editing
    private(set) var nameLine: String?
    private(set) var failure: String?

    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private let seat: Seat
    @ObservationIgnored private let holdsTask: Bool
    @ObservationIgnored private let originalStrengthRank: Int
    @ObservationIgnored private let allCredentials: [ConnectAgentModel.CredentialChoice]
    @ObservationIgnored private let storedManageAgents: ManageAgents?
    @ObservationIgnored private let tables: ProviderTables
    @ObservationIgnored private let onChanged: @MainActor () async -> Void
    @ObservationIgnored private var sent: (request: ChangeSeatRequest, key: IdempotencyKey)?

    init(
        api: any OwnerAPI, seat: Seat, credentials: [ConnectAgentModel.CredentialChoice], holdsTask: Bool = false,
        onChanged: @escaping @MainActor () async -> Void, tables: ProviderTables = .generated,
        agentActionsEnabled: Bool? = nil, boardReadOffered: Bool = false, offersManageAgents: Bool = false
    ) {
        offersAddActions = agentActionsEnabled == true
        mayAddActions = seat.mayAddActions ?? false
        self.boardReadOffered = boardReadOffered
        boardRead = seat.boardRead ?? BoardReadPermission()
        self.offersManageAgents = offersManageAgents
        let validCredentialIDs = Set(credentials.map(\.id))
        let sanitizedManage = seat.manageAgents.map { stored in
            ManageAgents(
                roles: stored.roles,
                credentialIDs: stored.credentialIDs.filter { validCredentialIDs.contains($0) },
                providers: stored.providers,
                mostAtOnce: stored.mostAtOnce)
        }
        self.storedManageAgents = sanitizedManage
        manage = ManageAgentsDraft(seat.manageAgents, validCredentialIDs: validCredentialIDs)
        self.api = api
        self.tables = tables
        self.seat = seat
        self.holdsTask = holdsTask
        self.allCredentials = credentials
        self.onChanged = onChanged
        name = seat.name
        modelName = seat.credentialID == nil ? "" : seat.model ?? ""
        effort = seat.effort ?? ""
        credentialID = seat.credentialID
        enabled = seat.enabled
        permissions = seat.permissions
        let stored = seat.strengthRank.flatMap(AgentStrength.init(rawValue:)) ?? .standard
        originalStrengthRank = stored.rawValue
        strengthRank = stored.rawValue
    }

    /// Reads the projects the board read can name; nothing is read unless offered.
    func load() async {
        guard boardReadOffered, let list = try? await api.listProjects() else { return }
        boardProjects = list.projects
    }

    var title: String { AgentsCopy.changeTitle.filled(["name": seat.name]) }

    var providerGroup: ProviderGroup { chosenProvider.group }

    // MARK: what the form offers

    /// Only an agent the app runs has a login to change.
    var offersLogin: Bool { seat.credentialID != nil }

    var modelProvider: Provider? { offersLogin ? chosenProvider : nil }

    var modelChoices: [AgentSettingChoice] {
        guard let modelProvider else { return [] }
        let stored = modelProvider == seat.provider && modelName == seat.model ? seat.model : nil
        let chosen = allCredentials.first { $0.id == credentialID }
        if let fixed = chosen?.fixedModelChoices { return fixed }
        return AgentSettingChoice.models(provider: modelProvider, installed: chosen?.toolVersion, stored: stored)
    }

    var effortChoices: [AgentSettingChoice] {
        guard let modelProvider else { return [] }
        let stored = modelProvider == seat.provider && modelName == seat.model && effort == seat.effort ? effort : nil
        return AgentSettingChoice.efforts(provider: modelProvider, model: modelName, stored: stored)
    }

    /// A stored effort may have no current choices for its model.
    var unavailableEffort: String? {
        guard let modelProvider, modelProvider == seat.provider, modelName == (seat.model ?? ""),
              ModelCatalog.entry(for: modelProvider)?.nativeEffort.value == true,
              let stored = seat.effort, !stored.isEmpty,
              effort.isEmpty || effort == stored, effortChoices.isEmpty
        else { return nil }
        return effort.isEmpty ? AgentsCopy.defaultModel.text : AgentSettingChoice.unavailable(stored).label
    }

    var canClearUnavailableEffort: Bool {
        guard unavailableEffort != nil, !effort.isEmpty, let modelProvider else { return false }
        // The server checks the model whenever the effort changes, so an
        // unlisted model still needs to be replaced before changing effort.
        return modelName.isEmpty || ModelCatalog.entry(for: modelProvider)?.model(modelName) != nil
    }

    func clearUnavailableEffort() {
        guard phase == .editing, canClearUnavailableEffort else { return }
        effort = ""
    }

    var reportedSettings: String? {
        guard !offersLogin else { return nil }
        guard let model = seat.model, !model.isEmpty else { return AgentsCopy.notReported.text }
        let settings = [model, seat.effort ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        return AgentsCopy.reportedModel.filled(["settings": settings])
    }

    var deliverNote: String? {
        holdsTask && seat.permissions.deliver && !permissions.deliver ? AgentsCopy.deliverOffNote.text : nil
    }

    /// The credentials the agent can move to: one whose harness cannot review
    /// (Antigravity's, today) is left out for a Reviewer (CL-8, FR-063).
    /// The credentials Manage agents may name: the ones that carry out work.
    var manageCredentials: [ConnectAgentModel.CredentialChoice] { allCredentials }

    var credentialChoices: [ConnectAgentModel.CredentialChoice] {
        seat.role == .reviewer ? allCredentials.filter { tables.canReview($0.provider) } : allCredentials
    }

    var geminiHiddenForReviewer: Bool {
        seat.role == .reviewer && allCredentials.contains { !tables.canReview($0.provider) }
    }

    /// "Login", or "Login or token" once a token is among the choices.
    var credentialLabel: String {
        (allCredentials.contains { $0.tokenModel != nil } ? AgentsCopy.loginOrTokenLabel : .loginLabel).text
    }

    var offersEffort: Bool { !effortChoices.isEmpty }

    /// What turning the agent on or off does (HE-27); nothing until the switch moves.
    var enabledNote: String? {
        guard enabled != seat.enabled else { return nil }
        return (enabled ? AgentsCopy.turnOnNote : AgentsCopy.turnOffNote).text
    }

    var isBusy: Bool { phase == .saving }

    private func provider(of login: UUID?) -> Provider {
        allCredentials.first { $0.id == login }?.provider ?? seat.provider
    }

    private var chosenProvider: Provider { provider(of: credentialID) }

    // MARK: what would be sent

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private static func setting(_ value: String, was: String?) -> Setting<String> {
        guard value != (was ?? "") else { return .keep }
        return value.isEmpty ? .clear : .set(value)
    }

    /// The change, or nil when nothing differs or the form is not valid: an
    /// empty name, or a login that is not one of the choices.
    var request: ChangeSeatRequest? {
        guard !trimmedName.isEmpty, AgentStrength(rawValue: strengthRank) != nil else { return nil }
        var login: Setting<UUID> = .keep
        if offersLogin, credentialID != seat.credentialID {
            guard let chosen = credentialID, credentialChoices.contains(where: { $0.id == chosen }) else { return nil }
            login = .set(chosen)
        }
        let model = offersLogin ? Self.setting(modelName, was: seat.model) : .keep
        let effortSetting = offersLogin ? Self.setting(effort, was: seat.effort) : .keep
        if case .set(let value) = model, !modelChoices.contains(where: { $0.value == value && $0.enabled }) {
            return nil
        }
        if case .set(let value) = effortSetting, !effortChoices.contains(where: { $0.value == value && $0.enabled }) {
            return nil
        }
        var manageSetting: Setting<ManageAgents> = .keep
        if offersManageAgents {
            guard let change = manage.change(from: storedManageAgents) else { return nil }
            manageSetting = change
        }
        let request = ChangeSeatRequest(
            name: trimmedName != seat.name ? trimmedName : nil,
            model: model,
            effort: effortSetting,
            strengthRank: strengthRank != originalStrengthRank ? .set(strengthRank) : .keep,
            credentialID: login,
            enabled: enabled != seat.enabled ? enabled : nil,
            permissions: permissions != seat.permissions ? permissions : nil,
            mayAddActions: offersAddActions && mayAddActions != (seat.mayAddActions ?? false) ? mayAddActions : nil,
            boardRead: boardReadOffered && boardRead != (seat.boardRead ?? BoardReadPermission()) ? boardRead : nil,
            manageAgents: manageSetting)
        return request == ChangeSeatRequest() ? nil : request
    }

    var canSave: Bool { phase == .editing && request != nil }

    // MARK: saving

    func save() async {
        guard phase == .editing, let request else { return }
        phase = .saving
        failure = nil
        nameLine = nil
        let key = (sent?.request == request ? sent?.key : nil) ?? IdempotencyKey()
        sent = (request, key)
        do {
            let outcome = try await api.changeSeat(seatID: seat.id, request, key: key)
            _ = try outcome.completedResult()
            sent = nil
            phase = .done
            await onChanged()
        } catch is CancellationError {
            phase = .editing
        } catch {
            phase = .editing
            if CommandKey.wasAnswered(error) { sent = nil }
            if case LeverageClientError.refused(let refusal) = error, refusal.code == .duplicateName {
                nameLine = ShellCopy.refusalDuplicateName.text
            } else {
                failure = ShellCopy.sentence(for: error).text
            }
        }
    }
}
