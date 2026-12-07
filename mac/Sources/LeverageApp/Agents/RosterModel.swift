import Foundation
import LeverageKit
import Observation

/// One agent on the roster: its name, what it is, what it is doing, and what
/// can be done to it (MA-2, MA-30). No strength rank is shown (MA-11).
struct RosterRow: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    /// "Builder. Building Fix rounding in invoice totals."
    let roleLine: String
    /// Provider, model, effort when shown, and whether the agent is on.
    let detailLine: String
    let providerLine: String
    let connectionLine: String
    let permissionsLine: String
    /// "Runs on Personal.", for an agent the app runs.
    let loginLine: String?
    let lastPolledLine: String
    let runChip: CardChip?
    let canStart: Bool
    let canStop: Bool
    let canPause: Bool
    let canResume: Bool
    let canChange: Bool
    /// What pausing does and does not do (HE-26), on a paused agent's row.
    let pausedNote: String?
    /// "Not tested for checking tasks." when the eval suites did not cover the seat (GA-11, RV-5).
    let notTestedNote: String?

    init(
        seat: Seat, loginName: String?, doing: String?, waitingFor: String? = nil, now: Date,
        testedProviders: [Provider] = ContractLists.orchestratorTestedProviders,
        generalTestedProviders: [Provider] = ContractLists.generalTestedProviders
    ) {
        id = seat.id
        name = seat.name
        let runsOnApp = seat.credentialID != nil
        let working = seat.enabled && !seat.paused
        let failure: AgentsCopy? = if runsOnApp && seat.runState == .stopped && seat.runStopReason == .error {
            switch seat.restartPending {
            case true?: .stateRestartPending
            case false?: .stateRestartFailed
            case nil: .stateError
            }
        } else {
            nil
        }
        if runsOnApp {
            connectionLine = failure?.text ?? (seat.runState == .running ? AgentsCopy.chipRunning : .chipNotRunning).text
        } else if seat.lastPolledAt == nil {
            connectionLine = AgentsCopy.stateNotConnectedYet.text
        } else {
            connectionLine = (seat.present == true ? AgentsCopy.stateConnectsOnItsOwn : .stateNotConnected).text
        }
        let state: String
        if seat.paused && seat.restartPending != false {
            state = AgentsCopy.statePaused.text
        } else if !seat.enabled {
            state = AgentsCopy.stateOff.text
        } else if runsOnApp {
            if let failure {
                state = failure.text
            } else if seat.runState != .running {
                state = doing.map { AgentsCopy.stateBuilding.filled(["task": $0]) } ?? AgentsCopy.stateNotRunning.text
            } else if let account = waitingFor {
                state = AgentsCopy.stateWaitingFor.filled(["account": account])
            } else {
                state = doing.map { AgentsCopy.stateBuilding.filled(["task": $0]) } ?? AgentsCopy.stateRunning.text
            }
        } else if seat.lastPolledAt == nil {
            state = AgentsCopy.stateNotConnectedYet.text
        } else if seat.present == true {
            state = doing.map { AgentsCopy.stateBuilding.filled(["task": $0]) } ?? AgentsCopy.stateConnectsOnItsOwn.text
        } else {
            state = AgentsCopy.stateNotConnected.text
        }
        roleLine = AgentsCopy.roleLine.filled(["role": AgentsCopy.role(seat.role).text, "state": state])

        let unselectedModel = runsOnApp ? AgentsCopy.defaultModel : .notReported
        let model = seat.model.flatMap { $0.isEmpty ? nil : $0 } ?? unselectedModel.text
        let nativeEffort = ModelCatalog.entry(for: seat.provider)?.nativeEffort.value == true
        let reportedEffort = seat.effort.flatMap { $0.isEmpty ? nil : AgentsCopy.effortNamed.filled(["effort": $0]) }
        let effort = runsOnApp ? (nativeEffort ? reportedEffort ?? AgentsCopy.defaultEffort.text : nil) : reportedEffort
        let onOff = (seat.paused ? AgentsCopy.pausedWord : seat.enabled ? .on : .off).text
        let provider = ProviderNames.name(seat.provider)
        detailLine = [provider, model, effort, onOff].compactMap { $0 }.joined(separator: " · ")
        let effortDefault = runsOnApp ? AgentsCopy.effortUnavailable : .effortNotReported
        providerLine = [provider, model, effort ?? effortDefault.text].joined(separator: " · ")
        let permissions: [(Bool, AgentsCopy)] = [
            (seat.permissions.work, .mayWork), (seat.permissions.deliver, .mayDeliver), (seat.permissions.create, .mayCreate),
        ]
        let allowed = permissions.filter { $0.0 }.map { $0.1.text.lowercased() }.joined(separator: ", ")
        permissionsLine = AgentsCopy.mayList.filled(["permissions": allowed.isEmpty ? AgentsCopy.mayNothing.text : allowed])
        loginLine = runsOnApp ? loginName.map { AgentsCopy.runsOn.filled(["login": $0]) } : nil

        if let polled = seat.lastPolledAt {
            let when = RelativeDateTimeFormatter().localizedString(for: polled, relativeTo: now)
            lastPolledLine = (runsOnApp ? AgentsCopy.lastAsked : .lastSeen).filled(["when": when])
        } else {
            lastPolledLine = AgentsCopy.neverAsked.text
        }

        if runsOnApp {
            runChip = seat.runState == .running
                ? CardChip(text: AgentsCopy.chipRunning.text, tone: .done)
                : CardChip(text: AgentsCopy.chipNotRunning.text, tone: .plain)
        } else {
            runChip = nil
        }
        canStart = runsOnApp && working && seat.runState != .running
        canStop = runsOnApp && seat.runState == .running
        canPause = working
        canResume = seat.paused
        canChange = true
        pausedNote = seat.paused ? AgentsCopy.pausedNote.text : nil
        let untested: Bool
        switch seat.role {
        case .general:
            untested = OrchestratorTesting.isUntested(
                provider: seat.provider, model: seat.model, connectsOnItsOwn: !runsOnApp, tested: generalTestedProviders)
        case .orchestrator:
            untested = OrchestratorTesting.isUntested(
                provider: seat.provider, model: seat.model, connectsOnItsOwn: !runsOnApp, tested: testedProviders)
        case .builder, .reviewer, .planner:
            untested = false
        }
        notTestedNote = untested ? AgentsCopy.notTestedForChecking.text : nil
    }
}

/// What the confirmation before Remove says.
struct PendingRemoval: Equatable, Sendable {
    let id: UUID
    let title: String
    let message: String
}

/// Commands shared by the cards and the Change sheet, with the roster read
/// that supplies current settings and account choices.
@MainActor
@Observable
final class RosterModel {
    enum State: Equatable, Sendable {
        case loading
        case loaded
        case failed(ShellCopy)
        /// The sign-in ended. The shell returns the app to Sign in.
        case signedOut
    }

    private enum Action: Hashable {
        case start(UUID), stop(UUID), remove(UUID), pause(UUID), resume(UUID)
    }

    private(set) var state: State = .loading
    private(set) var rows: [RosterRow] = []
    private(set) var pendingRemoval: PendingRemoval?
    private(set) var busy: Set<UUID> = []
    private(set) var working: [UUID: AgentsCopy] = [:]
    /// The Change sheet, while the owner has one open.
    private(set) var changing: ChangeAgentModel?
    private var failures: [UUID: String] = [:]

    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private let noteRead: @MainActor (Int) -> Void
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let timing: FollowTiming
    @ObservationIgnored private let testedProviders: [Provider]
    @ObservationIgnored private let tables: ProviderTables
    @ObservationIgnored private var seats: [UUID: Seat] = [:]
    /// The last roster read's `agent_actions_enabled`, which Connect and Change take.
    @ObservationIgnored private(set) var agentActionsEnabled: Bool?
    /// The last roster read's `board_read_offered`, which Connect and Change take.
    @ObservationIgnored private(set) var boardReadOffered = false
    @ObservationIgnored private var credentials: [ConnectAgentModel.CredentialChoice] = []
    @ObservationIgnored private var workingTaskHolders: Set<UUID> = []
    @ObservationIgnored private var keys: [Action: IdempotencyKey] = [:]
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var preparingChange = false

    init(
        api: any OwnerAPI, noteRead: @escaping @MainActor (Int) -> Void,
        now: @escaping () -> Date = Date.init,
        timing: FollowTiming = .normal, testedProviders: [Provider] = ContractLists.orchestratorTestedProviders,
        tables: ProviderTables = .generated
    ) {
        self.api = api
        self.tables = tables
        self.noteRead = noteRead
        self.now = now
        self.timing = timing
        self.testedProviders = testedProviders
    }

    func isBusy(_ id: UUID) -> Bool { busy.contains(id) }

    /// The line a command left on that row.
    func failure(for id: UUID) -> String? { failures[id] }

    // MARK: reading

    /// Reads the agents, and the credentials and the board for what each row says
    /// about them. The last two are a nicety: the roster shows without them.
    func load() async {
        generation += 1
        let mine = generation
        do {
            let seats = try await api.seats()
            var position = seats.asOfSeq
            var loginNames: [UUID: String] = [:]
            var accounts: [Credential] = []
            var doing: [UUID: String] = [:]
            var credentialChoices: [ConnectAgentModel.CredentialChoice] = []
            var workingTaskHolders: Set<UUID> = []
            do {
                let list = try await api.credentials()
                loginNames = Dictionary(
                    list.credentials.map { ($0.credential.id, $0.credential.name) }, uniquingKeysWith: { first, _ in first })
                accounts = list.credentials.map(\.credential)
                credentialChoices = list.credentials.filter { $0.credential.runsWork(tables) }
                    .sorted { $0.credential.position < $1.credential.position }.map(ConnectAgentModel.CredentialChoice.init)
                position = min(position, list.asOfSeq)
            } catch let error as TransportError where error.code == .unauthenticated {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {}
            do {
                let board = try await api.board()
                for entry in board.tasks where entry.task.state == .working || entry.task.state == .finishing {
                    guard let holder = entry.task.holderSeatID else { continue }
                    if doing[holder] == nil { doing[holder] = entry.task.title }
                    if entry.task.state == .working { workingTaskHolders.insert(holder) }
                }
                position = min(position, board.asOfSeq)
            } catch let error as TransportError where error.code == .unauthenticated {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {}
            guard mine == generation else { return }
            let at = now()
            let present = seats.seats.filter { $0.removedAt == nil }
            agentActionsEnabled = seats.agentActionsEnabled
            boardReadOffered = seats.boardReadOffered
            self.seats = Dictionary(present.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            credentials = credentialChoices
            self.workingTaskHolders = workingTaskHolders
            rows = present.map { seat in
                // The row says it only for an agent that is on and running.
                let waiting = AgentWait.account(for: seat, in: accounts, at: at, tables: tables).map(ProviderNames.account)
                return RosterRow(
                    seat: seat, loginName: seat.credentialID.flatMap { loginNames[$0] }, doing: doing[seat.id],
                    waitingFor: waiting, now: at, testedProviders: testedProviders)
            }
            state = .loaded
            noteRead(position)
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch let error as TransportError where error.code == .unauthenticated {
            if mine == generation { state = .signedOut }
        } catch {
            if mine == generation { state = .failed(ShellCopy.sentence(for: error)) }
        }
    }

    // MARK: Pause, Resume and Change

    /// Pause: the agent takes no new work. It stops no run (HE-26), so the row
    /// says what that means.
    func pause(_ id: UUID, presented: RosterRow? = nil) async {
        let row = presented ?? rows.first { $0.id == id }
        guard let row, row.id == id, row.canPause else { return }
        await run(.pause(row.id), working: .pausing, name: row.name)
    }

    func resume(_ id: UUID, presented: RosterRow? = nil) async {
        let row = presented ?? rows.first { $0.id == id }
        guard let row, row.id == id, row.canResume else { return }
        await run(.resume(row.id), working: .resuming, name: row.name)
    }

    /// Change: opens the sheet with this agent's values and the credentials it can
    /// move to. A saved change closes it and reads the roster again.
    func beginChange(_ id: UUID) {
        guard let seat = seats[id], rows.contains(where: { $0.id == id }) else { return }
        changing = ChangeAgentModel(
            api: api, seat: seat, credentials: credentials, holdsTask: workingTaskHolders.contains(id),
            onChanged: { [weak self] in
                self?.changing = nil
                await self?.load()
            }, tables: tables, agentActionsEnabled: agentActionsEnabled, boardReadOffered: boardReadOffered)
    }

    /// The floor only carries full seat details for enabled agents. Read the
    /// existing roster when Change needs the selected agent's current details,
    /// account choices and the permission warning for a Working task.
    func prepareChange(_ id: UUID) async {
        guard !preparingChange, changing == nil, busy.insert(id).inserted else { return }
        preparingChange = true
        failures[id] = nil
        defer {
            preparingChange = false
            busy.remove(id)
        }
        await load()
        switch state {
        case .loaded: beginChange(id)
        case .failed(let copy): failures[id] = copy.text
        case .loading, .signedOut: break
        }
    }

    func cancelChange() { changing = nil }

    // MARK: commands

    func start(_ id: UUID, presented: RosterRow? = nil) async {
        let row = presented ?? rows.first { $0.id == id }
        guard let row, row.id == id, row.canStart else { return }
        await run(.start(row.id), working: .starting, name: row.name)
    }

    func stop(_ id: UUID, presented: RosterRow? = nil) async {
        let row = presented ?? rows.first { $0.id == id }
        guard let row, row.id == id, row.canStop else { return }
        await run(.stop(row.id), working: .stopping, name: row.name)
    }

    /// Remove asks first.
    func askToRemove(_ id: UUID, name: String? = nil) {
        guard let name = name ?? rows.first(where: { $0.id == id })?.name else { return }
        pendingRemoval = PendingRemoval(
            id: id, title: AgentsCopy.removeTitle.filled(["name": name]), message: AgentsCopy.removeMessage.text)
    }

    func cancelRemoval() { pendingRemoval = nil }

    func confirmRemoval() async {
        guard let pending = pendingRemoval else { return }
        pendingRemoval = nil
        await run(.remove(pending.id), working: nil)
    }

    private func run(_ action: Action, working label: AgentsCopy?, name: String = "") async {
        let id: UUID
        switch action {
        case .start(let seat), .stop(let seat), .remove(let seat), .pause(let seat), .resume(let seat): id = seat
        }
        guard !busy.contains(id) else { return }
        busy.insert(id)
        working[id] = label
        failures[id] = nil
        defer {
            busy.remove(id)
            working[id] = nil
        }
        let key = keys[action] ?? IdempotencyKey()
        keys[action] = key
        do {
            let outcome: PlainOutcome
            switch action {
            case .start: outcome = try await api.startSeat(seatID: id, key: key)
            case .stop: outcome = try await api.stopSeat(seatID: id, key: key)
            case .remove: outcome = try await api.removeSeat(seatID: id, key: key)
            case .pause: outcome = try await api.pauseSeat(seatID: id, key: key)
            case .resume: outcome = try await api.resumeSeat(seatID: id, key: key)
            }
            _ = try outcome.completedResult()
            keys[action] = nil
            if let requestID = outcome.helperRequestID, label != nil {
                let follower = HelperRequestFollower(api: api, timing: timing)
                if let request = try await follower.follow(requestID, giveUpAfter: timing.quickGiveUpAfter),
                   !request.succeeded {
                    let line = action == .stop(id) ? AgentsCopy.stopFailed : .startFailed
                    failures[id] = line.filled(["name": name])
                }
            }
            await load()
        } catch is CancellationError {
            return
        } catch {
            if CommandKey.wasAnswered(error) { keys[action] = nil }
            failures[id] = ShellCopy.sentence(for: error).text
        }
    }
}
