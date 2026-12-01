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

    /// One login the owner can pick.
    struct LoginChoice: Identifiable, Equatable, Sendable {
        let id: UUID
        let provider: Provider
        /// "Claude, Personal"
        let label: String
        let toolVersion: String?

        init(id: UUID, provider: Provider, label: String, toolVersion: String? = nil) {
            self.id = id
            self.provider = provider
            self.label = label
            self.toolVersion = toolVersion
        }

        /// A login of the Credentials list, labelled by its provider and name, never its email.
        init(_ entry: CredentialWithReading) {
            let credential = entry.credential
            self.init(
                id: credential.id, provider: credential.provider, label: ProviderNames.account(credential),
                toolVersion: entry.reading?.toolVersion)
        }
    }

    /// The roles Connect offers, in the order shown by the picker (GA-10).
    static let roles: [SeatRole] = [.general, .builder, .reviewer, .planner, .orchestrator]

    var mode: Mode = .runOnLogin {
        didSet {
            guard mode != oldValue else { return }
            clearFormLines()
            modelName = ""
            effort = ""
        }
    }
    var role: SeatRole = .general {
        didSet {
            if role != oldValue { clearFormLines() }
            keepALoginPicked()
        }
    }
    var credentialID: UUID? {
        didSet {
            if loginProvider(for: oldValue) != loginProvider(for: credentialID) || !isModelAvailable {
                modelName = ""
                effort = ""
            }
        }
    }
    var name = "" {
        didSet { if name != oldValue { nameLine = nil } }
    }
    var provider: Provider
    var strengthRank = AgentStrength.standard.rawValue
    var connection: LandingPromptConnection = .http
    var modelName = "" {
        didSet {
            if !effortChoices.contains(where: { $0.value == effort }) { effort = "" }
        }
    }
    var effort = ""
    var permissions = SeatPermissions()

    private(set) var phase: Phase = .editing
    private(set) var loginRead: LoginRead = .loading
    private(set) var nameLine: String?
    private var connectFailure: String?
    private(set) var prompt: LandingPromptModel?
    private var allLogins: [LoginChoice] = []

    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private let copy: @MainActor (String) -> Void
    @ObservationIgnored private let onConnected: @MainActor () -> Void
    @ObservationIgnored private let testedProviders: [Provider]
    @ObservationIgnored private let tables: ProviderTables
    @ObservationIgnored private var sent: (request: ConnectSeatRequest, key: IdempotencyKey)?
    @ObservationIgnored private let generalTestedProviders: [Provider]
    @ObservationIgnored private var finished = false
    /// The login setup opens the form with, once (docs/onboarding/PRD.md).
    @ObservationIgnored private let preferredLoginID: UUID?
    /// The name to fill in with the preferred login; its label when nil.
    @ObservationIgnored private let preferredName: String?
    @ObservationIgnored private var preferenceApplied = false

    init(
        api: any OwnerAPI, copy: @escaping @MainActor (String) -> Void, onConnected: @escaping @MainActor () -> Void,
        testedProviders: [Provider] = ContractLists.orchestratorTestedProviders,
        generalTestedProviders: [Provider] = ContractLists.generalTestedProviders,
        preferredLoginID: UUID? = nil, preferredName: String? = nil, tables: ProviderTables = .generated
    ) {
        self.api = api
        self.tables = tables
        provider = tables.defaultProvider
        self.preferredLoginID = preferredLoginID
        self.preferredName = preferredName
        self.copy = copy
        self.onConnected = onConnected
        self.testedProviders = testedProviders
        self.generalTestedProviders = generalTestedProviders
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

    /// The logins the role can run on: a login whose harness cannot review
    /// (Antigravity's, today) is left out for a Reviewer (CL-8, FR-063).
    var logins: [LoginChoice] {
        role == .reviewer ? allLogins.filter { tables.canReview($0.provider) } : allLogins
    }

    var geminiHiddenForReviewer: Bool {
        role == .reviewer && allLogins.contains { !tables.canReview($0.provider) }
    }

    /// The provider whose tool the agent will run: the picked login's, or
    /// the one chosen for an agent that connects on its own.
    var chosenProvider: Provider? {
        switch mode {
        case .runOnLogin: selectedLogin?.provider
        case .connectsOnItsOwn: provider
        }
    }

    private var selectedLogin: LoginChoice? { logins.first { $0.id == credentialID } }

    private func loginProvider(for id: UUID?) -> Provider? {
        allLogins.first { $0.id == id }?.provider
    }

    var modelChoices: [AgentSettingChoice] {
        guard mode == .runOnLogin, let login = selectedLogin else { return [] }
        return AgentSettingChoice.models(provider: login.provider, installed: login.toolVersion)
    }

    var effortChoices: [AgentSettingChoice] {
        guard mode == .runOnLogin, let login = selectedLogin else { return [] }
        return AgentSettingChoice.efforts(provider: login.provider, model: modelName)
    }

    var offersEffort: Bool { !effortChoices.isEmpty }

    private var isModelAvailable: Bool {
        modelChoices.contains { $0.value == modelName && $0.enabled }
    }

    /// The owner chose Native and has yet to add any login.
    var needsLogin: Bool { mode == .runOnLogin && loginRead == .loaded && allLogins.isEmpty }

    var failure: String? {
        if mode == .runOnLogin, case .failed(let sentence) = loginRead { return sentence }
        return connectFailure
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isBusy: Bool { phase == .connecting }

    var canConnect: Bool {
        phase == .editing && !finished && !trimmedName.isEmpty
            && AgentStrength(rawValue: strengthRank) != nil
            && (mode == .connectsOnItsOwn || (loginRead == .loaded && isModelAvailable))
    }

    private func clearFormLines() {
        connectFailure = nil
    }

    private func keepALoginPicked() {
        if let current = credentialID, logins.contains(where: { $0.id == current }) { return }
        credentialID = logins.first?.id
    }

    /// The first read picks the preferred login, and names the agent after
    /// it when no name was typed. Later reads leave the owner's choice alone.
    private func applyPreferredLogin() {
        guard !preferenceApplied else { return }
        preferenceApplied = true
        guard let id = preferredLoginID, let login = logins.first(where: { $0.id == id }) else { return }
        credentialID = login.id
        if trimmedName.isEmpty { name = preferredName ?? login.label }
    }

    /// Reads the logins that can be picked.
    func load() async {
        guard !finished, !Task.isCancelled else { return }
        loginRead = .loading
        do {
            let list = try await api.credentials()
            guard !finished, !Task.isCancelled else { return }
            allLogins = list.credentials.filter { tables.runsWork($0.credential.provider) }.map(LoginChoice.init)
            applyPreferredLogin()
            keepALoginPicked()
            if mode == .runOnLogin && !isModelAvailable { modelName = "" }
            loginRead = .loaded
        } catch is CancellationError {
            return
        } catch {
            guard !finished, !Task.isCancelled else { return }
            loginRead = .failed(ShellCopy.sentence(for: error).text)
        }
    }

    // MARK: connecting

    private func makeRequest() -> ConnectSeatRequest? {
        let typed = trimmedName
        let effortText = effortChoices.contains { $0.value == effort } ? effort : ""
        switch mode {
        case .runOnLogin:
            guard let login = selectedLogin else { return nil }
            return ConnectSeatRequest(
                name: typed, role: role, provider: login.provider, model: modelName, effort: effortText,
                strengthRank: strengthRank, credentialID: login.id, permissions: permissions)
        case .connectsOnItsOwn:
            return ConnectSeatRequest(
                name: typed, role: role, provider: provider, strengthRank: strengthRank, permissions: permissions)
        }
    }

    /// Connect. The same form pressed again after the network failed sends the
    /// same command under the same key; a changed form gets a new key.
    func connect() async {
        guard canConnect, let request = makeRequest() else { return }
        phase = .connecting
        connectFailure = nil
        nameLine = nil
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
