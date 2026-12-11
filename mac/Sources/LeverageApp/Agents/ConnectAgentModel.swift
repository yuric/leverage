import Foundation
import LeverageKit
import Observation

/// Connects an agent on a login or shows a one-time landing prompt.
@MainActor
@Observable
final class ConnectAgentModel {
    enum Mode: Equatable, Sendable {
        case runOnLogin
        case connectsOnItsOwn
    }

    enum Phase: Equatable, Sendable {
        case editing
        case connecting
        /// A seat that connects by prompt: show the prompt it will use to join.
        case shown
        /// A seat the app runs: connected, and started by Leverage.
        case done
    }

    enum LoginRead: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    /// One credential the owner can pick: a login, or a token whose
    /// provider carries out work (FR-071).
    struct CredentialChoice: Identifiable, Equatable, Sendable {
        let id: UUID
        let provider: Provider
        /// "Claude, Personal", or "Claude API, Work · claude-sonnet-5-5" for a token.
        let label: String
        /// Account name alone, e.g. "Main", "Personal", "Work".
        let name: String
        /// Account plan when known, e.g. "Max", "Pro".
        let plan: String?
        let providerGroup: ProviderGroup
        let toolVersion: String?
        /// A token's model: its seat runs that model and no other (ADR 0024 item 7).
        let tokenModel: String?

        init(
            id: UUID, provider: Provider, label: String, name: String? = nil, plan: String? = nil,
            toolVersion: String? = nil, tokenModel: String? = nil
        ) {
            self.id = id
            self.provider = provider
            self.label = label
            let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.name = trimmedName.isEmpty ? label : trimmedName
            let trimmedPlan = plan?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.plan = trimmedPlan?.isEmpty == true ? nil : trimmedPlan
            self.providerGroup = provider.group
            self.toolVersion = toolVersion
            self.tokenModel = tokenModel
        }

        /// A credential of the Credentials list, labelled by its provider and
        /// name, never its email; a token also by its model.
        init(_ entry: CredentialWithReading) {
            let credential = entry.credential
            let account = ProviderNames.account(credential)
            let model = credential.kind == .apiToken ? credential.model : nil
            self.init(
                id: credential.id, provider: credential.provider,
                label: model.map { AgentsCopy.tokenChoice.filled(["account": account, "model": $0]) } ?? account,
                name: credential.name, plan: credential.plan,
                toolVersion: entry.reading?.toolVersion, tokenModel: model)
        }

        /// Concise subtitle for Step 1 account tiles; never includes `accountEmail`.
        var tileSubtitle: String {
            [ProviderNames.name(provider), plan, tokenModel ?? AgentsCopy.defaultModelShort.text]
                .compactMap { $0 }
                .joined(separator: " · ")
        }

        /// The model choices for an agent on it, or nil for a login's.
        var fixedModelChoices: [AgentSettingChoice]? { tokenModel.map(AgentSettingChoice.tokenModel) }
    }

    /// The roles Connect offers, in the order shown by the picker (GA-10).
    static let roles: [SeatRole] = [.general, .builder, .reviewer, .planner, .orchestrator]

    var mode: Mode = .runOnLogin {
        didSet {
            guard mode != oldValue else { return }
            clearFormLines()
            modelName = ""
            effort = ""
            fixTokenModel()
        }
    }
    var role: SeatRole = .general {
        didSet {
            if role != oldValue { clearFormLines() }
            keepACredentialPicked()
        }
    }
    var credentialID: UUID? {
        didSet {
            if credentialID != oldValue { clearFormLines() }
            if credentialProvider(for: oldValue) != credentialProvider(for: credentialID) || !isModelAvailable {
                modelName = ""
                effort = ""
            }
            fixTokenModel()
        }
    }
    /// Optional custom name typed by the owner inside Advanced; empty uses `autoName`.
    var customName = "" {
        didSet { if customName != oldValue { nameLine = nil } }
    }
    var name: String {
        get {
            customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? autoName : customName
        }
        set { customName = newValue }
    }
    var provider: Provider {
        didSet { if provider != oldValue { clearFormLines() } }
    }
    var strengthRank = AgentStrength.standard.rawValue
    var connection: LandingPromptConnection = .http
    var modelName = "" {
        didSet {
            if !effortChoices.contains(where: { $0.value == effort }) { effort = "" }
        }
    }
    var effort = ""
    var permissions = SeatPermissions()
    /// Add outward actions (FR-211); off for a new agent.
    var mayAddActions = false
    /// Whether the roster read the presenter holds said the server's agent
    /// actions switch is on; only then is the toggle shown and the value sent
    /// (FR-210). Off where no roster was read, as from Needs you.
    let offersAddActions: Bool
    /// The board read the owner chose; sent only while the server offers it (FR-213).
    var boardRead = BoardReadPermission()
    /// True while the roster read says the server offers the board read.
    private(set) var boardReadOffered = false
    /// The workspace's projects, read only while the board read is offered.
    private(set) var boardProjects: [Project] = []
    /// Manage agents, on with the default limits (FR-207, owner, 2026-12-08).
    var manage = ManageAgentsDraft()
    /// Whether the server's agent management switch is on: only then does the
    /// form offer Manage agents. Read when the form loads.
    private(set) var offersManageAgents = false

    private(set) var phase: Phase = .editing
    private(set) var loginRead: LoginRead = .loading
    private(set) var nameLine: String?
    private var connectFailure: String?
    /// Why Connect refused one more agent: the plan's count is reached
    /// (FR-193). The sheet shows it with See plans.
    private(set) var planRefusal: String?
    private(set) var prompt: LandingPromptModel?
    private var allCredentials: [CredentialChoice] = []

    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private let copy: @MainActor (String) -> Void
    @ObservationIgnored private let onConnected: @MainActor () -> Void
    @ObservationIgnored private let testedProviders: [Provider]
    @ObservationIgnored private let tables: ProviderTables
    /// Reads the plans and the subscription again and answers what the plan
    /// allows; nothing is limited where no check is given.
    @ObservationIgnored private let planCheck: @MainActor () async -> PlanEntitlements?
    /// Whether the session this screen was opened in is still the app's;
    /// nothing is sent once it is not.
    @ObservationIgnored private let sessionIsCurrent: @MainActor () -> Bool
    /// The roster read's `board_read_offered`, passed in by the presenter (FR-213).
    @ObservationIgnored private let offersBoardRead: Bool
    /// Reads the server's agent management switch; off where nothing is given.
    @ObservationIgnored private let agentManagement: @MainActor () async -> Bool
    @ObservationIgnored private var sent: (request: ConnectSeatRequest, key: IdempotencyKey)?
    @ObservationIgnored private let generalTestedProviders: [Provider]
    @ObservationIgnored private var finished = false
    /// The login setup opens the form with, once (docs/onboarding/PRD.md).
    @ObservationIgnored private let preferredLoginID: UUID?
    /// The name to fill in with the preferred login; its label when nil.
    private let binding: SolutionBinding?
    @ObservationIgnored private let preferredName: String?
    @ObservationIgnored private let existingAgentNames: [String]
    @ObservationIgnored private var preferenceApplied = false

    init(
        api: any OwnerAPI, copy: @escaping @MainActor (String) -> Void, onConnected: @escaping @MainActor () -> Void,
        testedProviders: [Provider] = ContractLists.orchestratorTestedProviders,
        generalTestedProviders: [Provider] = ContractLists.generalTestedProviders,
        preferredLoginID: UUID? = nil, preferredName: String? = nil,
        existingAgentNames: [String] = [],
        tables: ProviderTables = .generated,
        binding: SolutionBinding? = nil,
        planCheck: @escaping @MainActor () async -> PlanEntitlements? = { .unlimited },
        sessionIsCurrent: @escaping @MainActor () -> Bool = { true },
        agentActionsEnabled: Bool = false, boardReadOffered offered: Bool = false,
        agentManagement: @escaping @MainActor () async -> Bool = { false }
    ) {
        offersAddActions = agentActionsEnabled
        offersBoardRead = offered
        self.agentManagement = agentManagement
        self.api = api
        self.tables = tables
        self.planCheck = planCheck
        self.sessionIsCurrent = sessionIsCurrent
        provider = tables.defaultProvider
        self.binding = binding
        let checklistLoginID = binding == nil ? preferredLoginID : nil
        let agent = binding?.shownValues["agent"]
        self.preferredLoginID = agent?["credential_id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? checklistLoginID
        self.preferredName = binding == nil ? preferredName : nil
        self.existingAgentNames = existingAgentNames
        self.copy = copy
        self.onConnected = onConnected
        self.testedProviders = testedProviders
        self.generalTestedProviders = generalTestedProviders
        if let agent {
            customName = agent["name"]?.stringValue ?? ""
            role = agent["role"]?.stringValue.flatMap(SeatRole.init(rawValue:)) ?? .reviewer
            mode = self.preferredLoginID == nil ? .connectsOnItsOwn : .runOnLogin
            provider = agent["provider"]?.stringValue.flatMap(Provider.init(rawValue:)) ?? tables.defaultProvider
            strengthRank = agent["strength_rank"]?.intValue ?? strengthRank
            modelName = agent["model"]?.stringValue ?? ""
            effort = agent["effort"]?.stringValue ?? ""
            if let value = agent["permissions"], let data = try? LeverageJSON.encoder().encode(value),
               let settings = try? LeverageJSON.decoder().decode(SeatPermissions.self, from: data) { permissions = settings }
        } else if binding != nil {
            role = .reviewer
        }
    }

    /// Whether the chosen General or Orchestrator seat has eval coverage (GA-11, RV-5).
    var showsNotTestedNote: Bool {
        guard role == .general || role == .orchestrator else { return false }
        return OrchestratorTesting.isUntested(
            provider: chosenProvider, model: mode == .runOnLogin ? modelName : nil,
            connectsOnItsOwn: mode == .connectsOnItsOwn,
            tested: role == .general ? generalTestedProviders : testedProviders)
    }

    // MARK: the form

    /// The credentials the role can run on: one whose harness cannot review
    /// (Antigravity's, today) is left out for a Reviewer (CL-8, FR-063).
    var credentials: [CredentialChoice] {
        role == .reviewer ? allCredentials.filter { tables.canReview($0.provider) } : allCredentials
    }

    var geminiHiddenForReviewer: Bool {
        role == .reviewer && allCredentials.contains { !tables.canReview($0.provider) }
    }

    /// "Login", or "Login or token" once a token is among the choices.
    var credentialLabel: String {
        (allCredentials.contains { $0.tokenModel != nil } ? AgentsCopy.loginOrTokenLabel : .loginLabel).text
    }

    /// A token's seat runs the token's model: it is set whenever a token is picked.
    private func fixTokenModel() {
        guard mode == .runOnLogin, let model = selectedCredential?.tokenModel else { return }
        if modelName != model { modelName = model }
    }

    /// The provider whose tool the agent will run: the picked login's, or
    /// the one chosen for an agent that connects on its own.
    var chosenProvider: Provider? {
        switch mode {
        case .runOnLogin: selectedCredential?.provider
        case .connectsOnItsOwn: provider
        }
    }

    private var selectedCredential: CredentialChoice? { credentials.first { $0.id == credentialID } }

    private func credentialProvider(for id: UUID?) -> Provider? {
        allCredentials.first { $0.id == id }?.provider
    }

    var modelChoices: [AgentSettingChoice] {
        guard mode == .runOnLogin, let login = selectedCredential else { return [] }
        return login.fixedModelChoices ?? AgentSettingChoice.models(provider: login.provider, installed: login.toolVersion)
    }

    var effortChoices: [AgentSettingChoice] {
        guard mode == .runOnLogin, let login = selectedCredential else { return [] }
        return AgentSettingChoice.efforts(provider: login.provider, model: modelName)
    }

    var offersEffort: Bool { !effortChoices.isEmpty }

    private var isModelAvailable: Bool {
        modelChoices.contains { $0.value == modelName && $0.enabled }
    }

    /// The owner chose Native and has yet to add any login.
    var needsLogin: Bool { mode == .runOnLogin && loginRead == .loaded && allCredentials.isEmpty }

    var failure: String? {
        if mode == .runOnLogin, case .failed(let sentence) = loginRead { return sentence }
        return connectFailure
    }

    private var trimmedCustomName: String { customName.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Auto-generated name based on provider & role (or OB-41 preferred login name).
    var autoName: String {
        let taken = Set(existingAgentNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        if binding == nil, mode == .runOnLogin, let preferredLoginID, preferredLoginID == credentialID,
           let preferred = preferredName ?? selectedCredential?.label {
            return Self.deduplicateName(preferred, against: taken)
        }
        let base = "\(ProviderNames.name(chosenProvider ?? provider)) \(AgentsCopy.role(role).text)"
        return Self.deduplicateName(base, against: taken)
    }

    private static func deduplicateName(_ base: String, against taken: Set<String>) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return base }
        if !taken.contains(trimmed.lowercased()) { return trimmed }
        var suffix = 2
        while taken.contains("\(trimmed) \(suffix)".lowercased()) { suffix += 1 }
        return "\(trimmed) \(suffix)"
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var hasAdvancedCustomizations: Bool {
        let hasCustomRole = role == .planner || role == .orchestrator
        let hasCustomName = !trimmedCustomName.isEmpty
        let hasExplicitModel = mode == .runOnLogin && selectedCredential?.tokenModel == nil
            && !modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasEffort = mode == .runOnLogin && !effort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasStrength = strengthRank != AgentStrength.standard.rawValue
        let hasCustomPermissions = permissions != SeatPermissions() || (offersAddActions && mayAddActions)
        let hasBoardRead = boardReadOffered && boardRead.on
        let hasCustomManage = offersManageAgents && (!manage.isOn || !manage.usesDefaults)
        return hasCustomRole || hasCustomName || hasExplicitModel || hasEffort
            || hasStrength || hasCustomPermissions || hasBoardRead || hasCustomManage
    }

    var advancedSummary: String {
        guard hasAdvancedCustomizations else { return AgentsCopy.advancedDefaultSummary.text }
        var parts: [String] = []
        if role == .planner || role == .orchestrator { parts.append(AgentsCopy.role(role).text) }
        if !trimmedCustomName.isEmpty { parts.append(trimmedCustomName) }
        if mode == .runOnLogin, selectedCredential?.tokenModel == nil,
           !modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(modelName)
        }
        if mode == .runOnLogin, !effort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(AgentsCopy.effortNamed.filled(["effort": effort]))
        }
        if strengthRank != AgentStrength.standard.rawValue, let strength = AgentStrength(rawValue: strengthRank) {
            parts.append(strength.copy.text)
        }
        let extraFlags = permissions != SeatPermissions() || (offersAddActions && mayAddActions)
            || (boardReadOffered && boardRead.on) || (offersManageAgents && (!manage.isOn || !manage.usesDefaults))
        if extraFlags || parts.isEmpty || parts.count > 2 {
            return AgentsCopy.advancedCustomSummary.text
        }
        return parts.joined(separator: " · ")
    }

    var isBusy: Bool { phase == .connecting }

    var canConnect: Bool {
        phase == .editing && !finished && !trimmedName.isEmpty
            && AgentStrength(rawValue: strengthRank) != nil
            && (!offersManageAgents || manage.isComplete)
            && (mode == .connectsOnItsOwn || (loginRead == .loaded && isModelAvailable))
    }

    private func clearFormLines() {
        connectFailure = nil
        planRefusal = nil
        nameLine = nil
    }

    private func keepACredentialPicked() {
        if let current = credentialID, credentials.contains(where: { $0.id == current }) { return }
        credentialID = credentials.first?.id
    }

    /// The first read picks the preferred login; `autoName` handles its label
    /// without marking Advanced as customized. Later reads leave the owner's choice alone.
    private func applyPreferredLogin() {
        guard !preferenceApplied else { return }
        preferenceApplied = true
        guard let id = preferredLoginID, let login = credentials.first(where: { $0.id == id }) else { return }
        credentialID = login.id
        if let suggested = binding?.shownValues["agent"] {
            modelName = suggested["model"]?.stringValue ?? ""
            effort = suggested["effort"]?.stringValue ?? ""
        }
    }

    /// Reads the credentials that can be picked: those that run work.
    func load() async {
        guard !finished, !Task.isCancelled else { return }
        loginRead = .loading
        let switchIsOn = await agentManagement()
        guard !finished, !Task.isCancelled else { return }
        offersManageAgents = switchIsOn
        do {
            let list = try await api.credentials()
            guard !finished, !Task.isCancelled else { return }
            allCredentials = list.credentials.filter { $0.credential.runsWork(tables) }.map(CredentialChoice.init)
            applyPreferredLogin()
            keepACredentialPicked()
            if mode == .runOnLogin && !isModelAvailable { modelName = "" }
            fixTokenModel()
            loginRead = .loaded
        } catch is CancellationError {
            return
        } catch {
            guard !finished, !Task.isCancelled else { return }
            loginRead = .failed(ShellCopy.sentence(for: error).text)
        }
        await loadBoardRead()
    }

    /// The board read control shows only when the roster read offered it; a
    /// read that fails leaves it off.
    private func loadBoardRead() async {
        guard offersBoardRead, !finished, !Task.isCancelled else { return }
        let projects = (try? await api.listProjects().projects) ?? []
        guard !finished, !Task.isCancelled else { return }
        boardProjects = projects
        boardReadOffered = true
    }

    /// What Connect sends: nothing unless the control is offered and on.
    private var boardReadToSend: BoardReadPermission? {
        boardReadOffered && boardRead.on ? boardRead : nil
    }

    // MARK: connecting

    /// The credentials Manage agents may name: the ones that carry out work.
    var manageCredentials: [CredentialChoice] { allCredentials }

    private func makeRequest() -> ConnectSeatRequest? {
        let typed = trimmedName
        // Manage agents is on by default: nothing sent gives the default limits.
        let manageAgents: Setting<ManageAgents> = offersManageAgents ? (manage.connectSetting ?? .keep) : .keep
        let effortText = effortChoices.contains { $0.value == effort } ? effort : ""
        switch mode {
        case .runOnLogin:
            guard let login = selectedCredential else { return nil }
            return ConnectSeatRequest(
                name: typed, role: role, provider: login.provider, model: modelName, effort: effortText,
                strengthRank: strengthRank, credentialID: login.id, permissions: permissions,
                mayAddActions: offersAddActions ? mayAddActions : nil, boardRead: boardReadToSend,
                manageAgents: manageAgents)
        case .connectsOnItsOwn:
            return ConnectSeatRequest(
                name: typed, role: role, provider: provider, strengthRank: strengthRank, permissions: permissions,
                mayAddActions: offersAddActions ? mayAddActions : nil, boardRead: boardReadToSend,
                manageAgents: manageAgents)
        }
    }

    /// Connect. The same form pressed again after the network failed sends the
    /// same command under the same key; a changed form gets a new key.
    func connect() async {
        guard canConnect, var request = makeRequest() else { return }
        request.binding = binding
        phase = .connecting
        connectFailure = nil
        planRefusal = nil
        nameLine = nil
        // A Connect sent again under its key may already have its agent on
        // the roster, so only a new one is counted against the plan.
        if sent?.request != request, let refusal = await refusalByPlan() {
            guard !finished else { return }
            planRefusal = refusal
            phase = .editing
            return
        }
        guard !finished else { return }
        // The session can end while the roster is counted, before the app
        // has revoked it: nothing is sent after.
        guard sessionIsCurrent() else {
            planRefusal = SubscriptionCopy.signedOut.text
            phase = .editing
            return
        }
        let selectedConnection = request.credentialID == nil ? connection : nil
        let key = (sent?.request == request ? sent?.key : nil) ?? IdempotencyKey()
        sent = (request, key)
        do {
            let outcome = try await api.connectSeat(request, key: key)
            guard !finished else { return }
            guard let answer = try outcome.completedResult() else { throw LeverageClientError.invalidBody }
            sent = nil
            if let selectedConnection {
                let prompt = LandingPromptModel(api: api, copy: copy, seatID: answer.seatID, connection: selectedConnection)
                self.prompt = prompt
                phase = .shown
                onConnected()
                await prompt.issue()
            } else {
                phase = .done
                onConnected()
            }
        } catch is CancellationError {
            phase = .editing
        } catch {
            phase = .editing
            if CommandKey.wasAnswered(error) { sent = nil }
            if case LeverageClientError.refused(let refusal) = error, refusal.code == .duplicateName {
                nameLine = ShellCopy.refusalDuplicateName.text
            } else {
                connectFailure = ShellCopy.sentence(for: error).text
            }
        }
    }

    /// The plan's refusal when the agents on the roster that are not removed,
    /// app-run and connected alike, already reach its count (FR-193). A
    /// roster that cannot be read refuses nothing: Connect says what failed.
    private func refusalByPlan() async -> String? {
        // A session that ended during the check refuses: nothing is sent.
        guard let plan = await planCheck() else { return SubscriptionCopy.signedOut.text }
        guard let limit = plan.limit(.agents) else { return nil }
        guard let seats = try? await api.seats() else { return nil }
        let current = seats.seats.filter { $0.removedAt == nil }.count
        guard !plan.allowsAdding(.agents, current: current) else { return nil }
        return SubscriptionCopy.countRefusal(.agents, limit: limit, planName: plan.planName)
    }

    /// Done waits for the one-time landing prompt: closing while it loads
    /// would drop the only answer that carries the seat's token. A failed
    /// prompt may still be closed.
    var canFinish: Bool { prompt?.state != .loading }

    /// Closing the sheet drops the prompt and its token.
    func finish() {
        finished = true
        prompt?.close()
        prompt = nil
    }
}
