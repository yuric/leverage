import Foundation
import LeverageKit
import Observation

/// The app's phases (plan §2.2): the server starting or missing, create the
/// sign-in, sign in, ready. It owns what the whole window shares once the
/// owner is signed in: the events tail, the health line and the way the
/// screens reach the server, and it keeps the helper running while the owner
/// is signed in (PK-4).
@MainActor
@Observable
final class AppModel {
    enum Phase: Equatable, Sendable {
        /// Asking the server supervisor.
        case starting
        case releaseBlocked(ReleaseDecision)
        case dockerMissing
        case dockerStarting
        case dockerNotStarting
        case imageMissing
        case newerWorkspaceSchema
        case serverFailed
        /// The app's own services could not be made, as when its support
        /// folder cannot be used: nothing to do with Docker.
        case servicesUnavailable
        /// The database is still in Docker; its passwords are gone from the
        /// support folder.
        case databasePasswordsMissing
        /// The server was started but does not answer.
        case cannotReachServer
        case createSignIn
        case signIn
        case ready
    }

    private(set) var phase: Phase = .starting
    /// The sign-in screen's model, in the two sign-in phases.
    private(set) var signIn: SignInModel?
    /// What the screens share, once ready.
    private(set) var screens: ScreenContext?

    var isSignedIn: Bool { phase == .ready }
    var canSignOut: Bool {
        isSignedIn || (phase == .signIn && hasHostedSession && signIn?.isBusy == false)
    }

    private var hasHostedSession = false

    @ObservationIgnored private let runtime: any AppRuntime
    @ObservationIgnored private let makeOwnerAPI: @Sendable (URL, String?) -> any OwnerAPI
    @ObservationIgnored private let pollInterval: Duration
    @ObservationIgnored private let log = Log(component: "app")
    @ObservationIgnored private var apiURL: URL?
    /// The open session's bearer, for the device sign-out that ends it.
    @ObservationIgnored private var sessionToken: String?
    /// The open session's gate: closed when the session ends, so that none
    /// of its requests starts after (`SessionGate`).
    @ObservationIgnored private var sessionGate: SessionGate?
    @ObservationIgnored private var activeSessionGeneration: UUID?
    @ObservationIgnored private var helperStart: Task<Void, Never>?
    @ObservationIgnored private var releasePause: Task<Void, Never>?
    @ObservationIgnored private var helperStop: Task<Void, Never>?
    private(set) var availableUpdate: ReleaseUpdate?
    @ObservationIgnored private let installer: AppUpdateInstaller
    @ObservationIgnored private let sourceUpdate: @MainActor () async throws -> ReleaseUpdate?
    @ObservationIgnored private var sourceCheckGeneration = 0
    @ObservationIgnored private var nextSourceCheck: ContinuousClock.Instant?
    private static let sourceCheckInterval: Duration = .seconds(6 * 3600)
    private(set) var offlineDeadline: Date?
    @ObservationIgnored private var hostedLease: HostedWorkspaceLease?
    @ObservationIgnored private var leaseDeadline: Task<Void, Never>?
    @ObservationIgnored private var connectivity: Task<Void, Never>?
    @ObservationIgnored private var checkingAccount = false
    @ObservationIgnored private var hostedCheck: Task<Void, Never>?
    @ObservationIgnored private var hostedRecovery: Task<Void, Never>?
    @ObservationIgnored private let hostedCheckInterval: Duration
    @ObservationIgnored private let networkChanges: @Sendable () -> AsyncStream<Bool>
    @ObservationIgnored private var didLaunch = false
    @ObservationIgnored private var startupInProgress = false
    @ObservationIgnored private var isQuitting = false

    /// `makeOwnerAPI` builds the owner's API for an address and a session
    /// token (nil before signing in); the app passes `OwnerClient`, tests a fake.
    init(
        runtime: any AppRuntime, makeOwnerAPI: @escaping @Sendable (URL, String?) -> any OwnerAPI,
        pollInterval: Duration = .milliseconds(500), hostedCheckInterval: Duration = .seconds(15 * 60),
        networkChanges: @escaping @Sendable () -> AsyncStream<Bool> = HostedNetworkMonitor.changes,
        sourceUpdate: @escaping @MainActor () async throws -> ReleaseUpdate? = { try await AppModel.bundledSourceUpdate() },
        installer: AppUpdateInstaller? = nil
    ) {
        self.runtime = runtime
        self.makeOwnerAPI = makeOwnerAPI
        self.pollInterval = pollInterval
        self.hostedCheckInterval = hostedCheckInterval
        self.networkChanges = networkChanges
        self.sourceUpdate = sourceUpdate
        self.installer = installer ?? AppUpdateInstaller()
        self.installer.setup = { [weak self] in self?.screens?.setup }
    }

    // MARK: launch

    /// Starts the app once; the window may appear again without starting it again.
    func launch() async {
        guard !didLaunch else { return }
        didLaunch = true
        await start()
    }

    /// Starts the server if it is not running, then finds out whether the
    /// owner has a session, has a sign-in to create, or has one to use.
    func start() async {
        guard phase != .ready, !startupInProgress else { return }
        startupInProgress = true
        defer { startupInProgress = false }
        phase = .starting
        await releasePause?.value
        guard await releaseAllowsWork() else { return }
        let state = await startServer()
        switch state {
        case .running(let url): await openSession(at: url)
        case .dockerMissing: phase = .dockerMissing
        case .dockerStarting: phase = .dockerStarting
        case .dockerNotStarting: phase = .dockerNotStarting
        case .imageMissing: phase = .imageMissing
        case .newerWorkspaceSchema: phase = .newerWorkspaceSchema
        case .notStarted: phase = .servicesUnavailable
        case .databasePasswordsMissing: phase = .databasePasswordsMissing
        case .starting, .failed: phase = .serverFailed
        }
    }

    /// Check before touching Docker, and before an active workspace is revalidated.
    private func releaseAllowsWork() async -> Bool {
        guard let gate = runtime.releaseGate else { return true }
        let generation = activeSessionGeneration
        let previousPhase = phase
        let decision = await gate.check { runtime.hostedAccount?.offlineReleaseDeadline() }
        guard !Task.isCancelled, !isQuitting, generation == activeSessionGeneration, phase == previousPhase else {
            return false
        }
        // A fetch that failed, such as one that timed out while the release permit still
        // holds, keeps the last offer a successful check made. A manifest that was read
        // keeps it only if it still names that build, even when its updater fields are unreadable.
        if gate.updateChecked {
            availableUpdate = gate.availableUpdate
        } else if let named = gate.unreadableUpdateBuildID, availableUpdate?.buildID != named {
            availableUpdate = nil
        }
        guard decision != .allowed else { return true }
        activeSessionGeneration = nil
        availableUpdate = nil
        hostedCheck?.cancel()
        hostedRecovery?.cancel()
        leaseDeadline?.cancel()
        connectivity?.cancel()
        checkingAccount = false
        screens?.board.stop()
        screens?.feed.stop()
        closeSession()
        screens = nil
        signIn = nil
        hostedLease = nil
        offlineDeadline = nil
        phase = .releaseBlocked(decision)
        let stopping = stopHelper()
        let server = runtime.server
        let pause = Task {
            await stopping.value
            await server.pauseForRelease()
        }
        releasePause = pause
        await pause.value
        return false
    }

    static func bundledSourceUpdate(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> ReleaseUpdate? {
        guard environment[EnvironmentKeys.updateCheck] != "off",
              Bundle.main.bundleIdentifier == "local.leverage.app",
              let info = Bundle.main.infoDictionary,
              let version = info["CFBundleShortVersionString"] as? String else { return nil }
        return try await ReleaseGate.sourceUpdate(version: version, revision: info["LeverageSourceRevision"] as? Int)
    }

    @discardableResult
    func refreshUpdate(forceSourceCheck: Bool = true) async -> ReleaseUpdate? {
        guard case .offered(let update) = await refreshOffer(forceSourceCheck: forceSourceCheck) else { return nil }
        return update
    }

    /// The offer as a fresh check sees it. A check that could not read the release record
    /// is unknown, not a withdrawn offer.
    func currentOffer() async -> AppUpdateInstaller.OfferStatus {
        await refreshOffer(forceSourceCheck: true)
    }

    private func refreshOffer(forceSourceCheck: Bool) async -> AppUpdateInstaller.OfferStatus {
        guard isSignedIn, !isQuitting, let generation = activeSessionGeneration else { return .unknown }
        var checked = true
        if let gate = runtime.releaseGate {
            let allowed = await releaseAllowsWork()
            checked = gate.updateChecked
            guard allowed else { return checked ? .notOffered : .unknown }
        } else {
            if !forceSourceCheck, let nextSourceCheck, nextSourceCheck > .now {
                return availableUpdate.map(AppUpdateInstaller.OfferStatus.offered) ?? .notOffered
            }
            sourceCheckGeneration += 1
            let attempt = sourceCheckGeneration
            let update: ReleaseUpdate?
            do { update = try await sourceUpdate() } catch { update = nil; checked = false }
            guard !Task.isCancelled, attempt == sourceCheckGeneration,
                  generation == activeSessionGeneration, !isQuitting else { return .unknown }
            nextSourceCheck = .now.advanced(by: Self.sourceCheckInterval)
            // A failed check keeps the offer it could not confirm, so Update App stays
            // visible: choosing it again forces a fresh check.
            if checked { availableUpdate = update }
        }
        // A kept offer that this check could not confirm is unknown, not offered.
        guard generation == activeSessionGeneration, !isQuitting, checked else { return .unknown }
        return availableUpdate.map(AppUpdateInstaller.OfferStatus.offered) ?? .notOffered
    }

    /// Public releases already refresh while signed in. Source builds check
    /// when the window becomes active and every six hours it stays active.
    func watchSourceUpdates() async {
        guard runtime.releaseGate == nil else { return }
        while !Task.isCancelled, isSignedIn, !isQuitting {
            await refreshUpdate(forceSourceCheck: false)
            guard isSignedIn, !isQuitting else { return }
            // An explicit refresh can supersede this fetch before setting a deadline.
            let wake = nextSourceCheck ?? .now.advanced(by: Self.sourceCheckInterval)
            do { try await Task.sleep(until: wake, clock: .continuous) } catch { return }
        }
    }

    func activateUpdate(_ update: ReleaseUpdate) async -> AppUpdateInstaller.Outcome {
        await installer.activate(update) { [weak self] in await self?.currentOffer() ?? .unknown }
    }

    /// The start-up screens' Check again and Try again.
    func checkAgain() async { await start() }

    /// Starts the server while showing what it is doing meanwhile.
    private func startServer() async -> ServerState {
        let server = runtime.server
        let watcher = Task { [weak self, pollInterval] in
            while !Task.isCancelled {
                let state = await server.state()
                self?.showMidway(state)
                try? await Task.sleep(for: pollInterval)
            }
        }
        let final = await server.start()
        watcher.cancel()
        await watcher.value
        return final
    }

    private func showMidway(_ state: ServerState) {
        guard phase != .ready, signIn == nil else { return }
        switch state {
        case .dockerMissing: phase = .dockerMissing
        case .dockerStarting: phase = .dockerStarting
        case .dockerNotStarting: phase = .dockerNotStarting
        case .imageMissing: phase = .imageMissing
        case .newerWorkspaceSchema: phase = .newerWorkspaceSchema
        case .starting: phase = .starting
        case .notStarted, .running, .failed, .databasePasswordsMissing: break
        }
    }

    // MARK: the session

    private func openSession(at url: URL) async {
        apiURL = url
        if let hosted = runtime.hostedAccount {
            do {
                if let access = try await restoredAccess(hosted, at: url, revoking: { [self] stale in
                    await runtime.helper.stop()
                    try await revokeLocal(stale, at: url)
                }) {
                    apply(access)
                    enterReady(url: url, token: access.lease.localToken)
                } else {
                    beginHostedSignIn(hosted, url: url)
                    // A hosted session signed out here before is still in
                    // the Keychain and not yet revoked: say so again.
                    if hosted.hostedSignOutUnsettled { signIn?.showSignOutNotRecorded() }
                }
            } catch {
                if let failure = error as? TransportError, failure.code == .unauthenticated {
                    hosted.beginRevocation()
                }
                beginHostedSignIn(hosted, url: url)
                signIn?.reportFailure(error)
                try? await hosted.finishRevocation { stale in
                    await self.runtime.helper.stop()
                    try await self.revokeLocal(stale, at: url)
                }
                recoverHostedAccount(hosted, url: url, after: error)
            }
            return
        }
        // A session that cannot be read is no session (MA-7).
        let kept = try? runtime.sessions.load()
        if let kept {
            let signedIn = makeOwnerAPI(url, kept)
            do {
                _ = try await signedIn.systemHealth()
                enterReady(url: url, token: kept)
                return
            } catch let error as TransportError where error.code == .unauthenticated {
                try? runtime.sessions.clear()
            } catch {
                phase = .cannotReachServer
                return
            }
        }
        let api = makeOwnerAPI(url, nil)
        do {
            let setup = try await api.setupState()
            beginSignIn(mode: setup.ownerExists ? .signIn : .create, api: api, url: url)
        } catch {
            phase = .cannotReachServer
        }
    }

    private func restoredAccess(
        _ account: HostedAccountAccess, at url: URL, revoking: @escaping HostedAccountAccess.Revoker
    ) async throws -> HostedWorkspaceAccess? {
        guard let access = try await account.restore(at: url, revoking: revoking) else { return nil }
        if access.offline {
            do {
                _ = try await makeOwnerAPI(url, access.lease.localToken).systemHealth()
            } catch let error as TransportError where error.code == .workspaceLocked {
                throw HostedSessionError.onlineRequired
            }
            _ = try account.checkpoint(access.lease)
        }
        return access
    }

    private func beginHostedSignIn(_ account: HostedAccountAccess, url: URL) {
        hasHostedSession = (try? account.sessions.load()) != nil
        signIn = SignInModel(hosted: { [weak self] request in
            guard let self, await self.releaseAllowsWork() else { throw CancellationError() }
            self.hostedRecovery?.cancel()
            defer { self.hasHostedSession = (try? account.sessions.load()) != nil }
            let access = try await account.signIn(request, at: url, revoking: { stale in
                try await self.revokeLocal(stale, at: url)
            })
            self.apply(access)
            return access.lease.localToken
        }, adopt: { [weak self] proof in
            guard let self, await self.releaseAllowsWork() else { throw CancellationError() }
            self.hostedRecovery?.cancel()
            defer { self.hasHostedSession = (try? account.sessions.load()) != nil }
            guard let access = try await account.restore(at: url, localPassword: proof, revoking: { stale in
                try await self.revokeLocal(stale, at: url)
            }) else { throw HostedSessionError.rejected }
            self.apply(access)
            return access.lease.localToken
        }, client: account.client, allowsAccountRequest: { [weak self] in
            await self?.releaseAllowsWork() == true
        }, onSignedIn: { [weak self] local in
            self?.enterReady(url: url, token: local)
        })
        phase = .signIn
    }

    private func beginSignIn(mode: SignInModel.Mode, api: any OwnerAPI, url: URL) {
        signIn = SignInModel(mode: mode, api: api) { [weak self] token in
            self?.signedIn(token: token, at: url)
        }
        phase = mode == .create ? .createSignIn : .signIn
    }

    private func signedIn(token: String, at url: URL) {
        do {
            try runtime.sessions.save(token)
        } catch {
            // The session works until the app closes; the next launch asks again.
            log.warning("the session could not be kept: \(error.localizedDescription)")
        }
        enterReady(url: url, token: token)
    }

    private func enterReady(url: URL, token: String) {
        hostedRecovery?.cancel()
        hostedRecovery = nil
        // Every request of this session, its owner commands and their
        // retries, is bound to its gate; the requests that end it are not.
        closeSession()
        let gate = SessionGate()
        let raw = makeOwnerAPI(url, token).sending(while: gate)
        let generation = UUID()
        let guarded = SessionGuard(base: raw, onUnauthenticated: { [weak self] in
            guard let self, self.activeSessionGeneration == generation else { return }
            if self.runtime.hostedAccount != nil {
                self.endHostedSession(generation: generation, error: HostedSessionError.onlineRequired) {
                    $0.beginRevocation()
                }
            } else {
                self.sessionEnded(generation: generation)
            }
        }, onWorkspaceLocked: { [weak self] in
            guard let self, self.runtime.hostedAccount != nil,
                  self.activeSessionGeneration == generation else { return }
            self.endHostedSession(generation: generation, error: HostedSessionError.onlineRequired) {
                $0.beginRevocation()
            }
        })
        let feed = EventFeed(owner: guarded)
        let health = HealthLineModel(owner: guarded, helper: runtime.helper, server: runtime.server)
        sessionToken = token
        sessionGate = gate
        // The hosted session of this lease is the one the session's clients
        // and the helper are handed, and whatever ends the session in
        // `HostedAccountAccess` closes this gate first.
        if let account = runtime.hostedAccount, let lease = hostedLease {
            account.opened(lease, gate: gate)
        }
        activeSessionGeneration = generation
        screens = ScreenContext(
            owner: guarded, feed: feed, health: health, runtime: runtime,
            // The hosted account the lease was granted to: its subscription
            // alone is shown. A build with no hosted account shows none kept.
            subscriptionAccount: runtime.hostedAccount == nil ? nil : hostedLease?.accountID,
            sessionIsCurrent: { [weak self] in self?.activeSessionGeneration == generation },
            onSubscriptionSignedOut: { [weak self] in self?.subscriptionSignedOut(generation: generation) },
            gate: gate)
        signIn = nil
        phase = .ready
        // The helper starts after the owner signs in, and never blocks the window (PK-4).
        guard !isQuitting else { return }
        if let account = runtime.hostedAccount {
            watchHostedAccount(account, url: url, generation: generation)
        }
        let stopping = helperStop
        helperStop = nil
        let runtime = runtime
        helperStart = Task {
            await stopping?.value
            _ = await runtime.helper.start(apiBaseURL: url, issuer: OwnerHelperTokenIssuer(owner: guarded))
        }
    }

    /// The subscription service refused the hosted session (its 401), or
    /// this Mac has none. The subscription service is the account service,
    /// so this is handled as that service's own refusal of the session
    /// (`HostedAccountAccess.restore` and `deleteAccount`): the Keychain
    /// session is cleared, this Mac's offline access is revoked, whatever
    /// time it had left, and Sign in shows. A build with no hosted account
    /// has no subscription service to refuse.
    private func subscriptionSignedOut(generation: UUID) {
        guard activeSessionGeneration == generation, runtime.hostedAccount != nil else { return }
        endHostedSession(generation: generation, error: HostedSessionError.rejected) {
            $0.beginRevocation()
            try? $0.sessions.clear()
        }
    }

    private func apply(_ access: HostedWorkspaceAccess) {
        hostedLease = access.lease
        offlineDeadline = access.offline ? access.lease.offlineDeadline : nil
    }

    private func watchHostedAccount(_ account: HostedAccountAccess, url: URL, generation: UUID) {
        hostedCheck?.cancel()
        leaseDeadline?.cancel()
        connectivity?.cancel()
        hostedCheck = Task { [weak self] in
            var previousCheck = ContinuousClock.now
            while !Task.isCancelled {
                guard let delay = self?.nextHostedCheck else { return }
                do { try await Task.sleep(until: previousCheck.advanced(by: delay), clock: .continuous) }
                catch { return }
                previousCheck = .now
                await self?.checkHostedAccount(account, url: url, generation: generation)
            }
        }
        connectivity = Task { [weak self, networkChanges] in
            var previous: Bool?
            for await available in networkChanges() {
                guard !Task.isCancelled else { return }
                if previous == false, available {
                    await self?.checkHostedAccount(account, url: url, generation: generation)
                }
                previous = available
            }
        }
        leaseDeadline = Task { [weak self] in
            while !Task.isCancelled, let lease = self?.hostedLease {
                do {
                    if let deadline = self?.runtime.releaseGate?.deadline, deadline <= Date() {
                        guard await self?.releaseAllowsWork() == true else { return }
                    }
                    let (observed, remaining) = try account.checkpoint(lease)
                    self?.hostedLease = observed
                    if self?.offlineDeadline != nil { self?.offlineDeadline = observed.offlineDeadline }
                    let delay = min(.seconds(remaining), self?.leaseCheckInterval ?? .seconds(1))
                    try await Task.sleep(for: delay)
                } catch is CancellationError {
                    return
                } catch {
                    self?.endHostedSession(generation: generation, error: error)
                    return
                }
            }
        }
    }

    private var leaseCheckInterval: Duration { min(hostedCheckInterval, .seconds(5)) }

    private var nextHostedCheck: Duration {
        offlineDeadline == nil ? hostedCheckInterval : min(hostedCheckInterval, .seconds(60))
    }

    private func checkHostedAccount(_ account: HostedAccountAccess, url: URL, generation: UUID) async {
        guard activeSessionGeneration == generation, !checkingAccount else { return }
        checkingAccount = true
        defer { if activeSessionGeneration == generation { checkingAccount = false } }
        guard await releaseAllowsWork(), activeSessionGeneration == generation else { return }
        do {
            let access = try await account.restore(at: url, revoking: { try await self.revokeLocal($0, at: url) })
            guard let access else { throw HostedSessionError.rejected }
            guard activeSessionGeneration == generation else { return }
            let replaced = hostedLease?.localToken != access.lease.localToken
            apply(access)
            if replaced {
                screens?.board.stop()
                screens?.feed.stop()
                stopHelper()
                checkingAccount = false
                enterReady(url: url, token: access.lease.localToken)
            }
        } catch is CancellationError {
            return
        } catch {
            endHostedSession(generation: generation, error: error)
        }
    }

    /// The one way the app ends the open session other than Sign out, which
    /// does the same in its own order: the gate closes first, before
    /// `recording` or anything after it asks the Keychain or the network,
    /// so no request of the session starts while they wait. `recording`
    /// is what this end has to record for the hosted account.
    private func endHostedSession(
        generation: UUID, error: any Error, recording: (HostedAccountAccess) -> Void = { _ in }
    ) {
        guard generation == activeSessionGeneration else { return }
        sessionGate?.close()
        if let account = runtime.hostedAccount { recording(account) }
        let token = sessionToken
        sessionEnded(generation: generation)
        signIn?.reportFailure(error)
        if let account = runtime.hostedAccount, let url = apiURL {
            Task { try? await account.finishRevocation { try await self.revokeLocal($0, at: url) } }
            recoverHostedAccount(account, url: url, after: error)
        } else if let token, let url = apiURL {
            Task { _ = try? await makeOwnerAPI(url, token).signOut(key: IdempotencyKey()) }
        }
    }

    private func recoverHostedAccount(_ account: HostedAccountAccess, url: URL, after initialError: any Error) {
        guard Self.mayHoldHostedSession(account), initialError as? HostedSessionError != .wrongOwner,
              initialError as? HostedSessionError != .localPasswordRequired else { return }
        hostedRecovery?.cancel()
        hostedRecovery = Task { [weak self] in
            while !Task.isCancelled, self?.phase == .signIn, self?.signIn?.mode != .localPassword {
                guard let regularInterval = self?.hostedCheckInterval else { return }
                do { try await Task.sleep(for: min(regularInterval, .seconds(60))) }
                catch { return }
                guard let self, self.phase == .signIn, let form = self.signIn else { return }
                // Registration and verification are transient screens. Wait for the owner
                // to return to sign-in without interrupting their input or submission.
                guard form.canRecoverHostedSession else { continue }
                guard await self.releaseAllowsWork(), !Task.isCancelled, self.signIn === form else { return }
                guard form.canRecoverHostedSession else { continue }
                do {
                    let access = try await self.restoredAccess(account, at: url, revoking: {
                        try await self.revokeLocal($0, at: url)
                    })
                    try Task.checkCancellation()
                    guard self.signIn === form, let access else { return }
                    guard form.canRecoverHostedSession else { continue }
                    self.apply(access)
                    self.enterReady(url: url, token: access.lease.localToken)
                    return
                } catch is CancellationError {
                    return
                } catch let failure {
                    guard !Task.isCancelled, self.signIn === form else { return }
                    if form.canRecoverHostedSession { form.reportFailure(failure) }
                    if let local = failure as? TransportError, local.code == .unauthenticated {
                        account.beginRevocation()
                    }
                    self.hasHostedSession = (try? account.sessions.load()) != nil
                    guard Self.mayHoldHostedSession(account) else { return }
                }
            }
        }
    }

    /// Whether the Keychain may hold a hosted session: it holds one, or it
    /// cannot be read now. Only a read that succeeded and found none says
    /// there is nothing to recover; a Keychain that cannot be read for a
    /// moment is asked again while the workspace stays locked.
    private static func mayHoldHostedSession(_ account: HostedAccountAccess) -> Bool {
        do { return try account.sessions.load() != nil } catch { return true }
    }

    private func revokeLocal(_ bearer: String, at url: URL) async throws {
        let key = IdempotencyKey()
        let result = try await makeOwnerAPI(url, bearer).signOut(key: key)
        guard result.key == key.value, result.command == .signOut, try result.completedResult() == .object([:]) else {
            throw HostedSessionError.invalidResponse
        }
    }

    /// Sign out in the app menu and the account menu (MA-6): ends the
    /// session on the server when it can be reached, and here either way.
    /// With a hosted account, the sign-out has two halves, each settled on
    /// its own: the lease (recorded on this Mac, or acknowledged by the
    /// device API) and the hosted session (forgotten by the Keychain, or
    /// revoked by the account service; its file in the record alone does
    /// not settle it, since a build before the record reads the Keychain
    /// only). When either is unsettled, the Sign in screen says so: this
    /// process reopens nothing until the next sign-in, but the next launch,
    /// or an earlier build, may not know of the sign-out. The record is
    /// written before the Keychain is read (`HostedAccountAccess.signOut`).
    func signOut() async {
        guard canSignOut else { return }
        if let account = runtime.hostedAccount, let url = apiURL {
            // The gate closes first: the Keychain work below can wait, and
            // no request of this session may start while it does.
            sessionGate?.close()
            hostedRecovery?.cancel()
            let recorded = account.signOut()
            if let generation = activeSessionGeneration {
                sessionEnded(generation: generation)
            } else {
                beginHostedSignIn(account, url: url)
            }
            let form = signIn
            async let local: Void? = try? account.finishRevocation { try await self.revokeLocal($0, at: url) }
            let hostedSettled = await account.finishHostedSignOut()
            let acknowledged = await local != nil
            if !(recorded.lease || acknowledged) || !hostedSettled {
                log.warning("the sign-out could not be recorded on this Mac, nor acknowledged by the services")
                if signIn === form { form?.showSignOutNotRecorded() }
            }
        } else if let token = sessionToken, let url = apiURL, let generation = activeSessionGeneration {
            sessionEnded(generation: generation)
            _ = try? await makeOwnerAPI(url, token).signOut(key: IdempotencyKey())
        }
    }

    /// Whether Settings offers Delete account: signed in with a hosted account (FR-086).
    var canDeleteHostedAccount: Bool { isSignedIn && runtime.hostedAccount != nil }

    /// Deletes the hosted account with its current password (FR-086). On
    /// success this Mac signs out as Sign out does and the sign-in screen says
    /// the account is deleted; the workspace stays on disk, locked to the
    /// deleted account. A wrong password or an outage changes nothing here.
    func deleteHostedAccount(password: String) async throws {
        guard let account = runtime.hostedAccount, let url = apiURL, let generation = activeSessionGeneration else {
            throw HostedSessionError.onlineRequired
        }
        let deleted = hostedLease?.accountID
        do {
            try await account.deleteAccount(password: password)
        } catch HostedSessionError.rejected {
            endHostedSession(generation: generation, error: HostedSessionError.rejected)
            throw HostedSessionError.rejected
        }
        // The session the deletion was asked in is over, by another way.
        // The confirmation is of the account: a session opened since for
        // the same account, by signing in again, is the deleted account's
        // and ends as this one would; one of another account is left as
        // it is. The deleted account's access is revoked all the same
        // (`HostedAccountAccess.deleteAccount`), and finished here.
        guard activeSessionGeneration == generation else {
            if let current = activeSessionGeneration {
                if let deleted, hostedLease?.accountID == deleted {
                    hostedRecovery?.cancel()
                    sessionEnded(generation: current)
                    signIn?.showAccountDeleted()
                }
            } else {
                // The workspace locked before the confirmation came and no
                // session has opened since: the owner is at Sign in, and
                // is told there that the account is deleted (FR-086),
                // without losing what they typed or a sign-in in progress
                // (ADR 0041, finding 8).
                signIn?.noteAccountDeleted()
            }
            _ = try? await account.finishRevocation { try await self.revokeLocal($0, at: url) }
            return
        }
        hostedRecovery?.cancel()
        sessionEnded(generation: generation)
        signIn?.showAccountDeleted()
        _ = try? await account.finishRevocation { try await self.revokeLocal($0, at: url) }
    }

    /// The session is over, by Sign out or by a 401 from any call: forget it,
    /// stop what ran for it and show Sign in. Does nothing twice.
    private func sessionEnded(generation: UUID) {
        guard phase == .ready, activeSessionGeneration == generation, let url = apiURL else { return }
        activeSessionGeneration = nil
        availableUpdate = nil
        nextSourceCheck = nil
        hostedCheck?.cancel()
        hostedCheck = nil
        leaseDeadline?.cancel()
        connectivity?.cancel()
        checkingAccount = false
        hostedLease = nil
        offlineDeadline = nil
        screens?.board.stop()
        screens?.feed.stop()
        closeSession()
        screens = nil
        try? runtime.sessions.clear()
        stopHelper()
        if let hosted = runtime.hostedAccount {
            beginHostedSignIn(hosted, url: url)
        } else {
            beginSignIn(mode: .signIn, api: makeOwnerAPI(url, nil), url: url)
        }
    }

    /// Closes the open session's gate: from here no request of it starts.
    private func closeSession() {
        sessionGate?.close()
        screens?.interactions?.end()
        runtime.hostedAccount?.closed()
        sessionGate = nil
        sessionToken = nil
    }

    /// A replacement session waits for this stop, as does a concurrent quit.
    @discardableResult
    private func stopHelper() -> Task<Void, Never> {
        if let helperStop { return helperStop }
        let starting = helperStart
        helperStart = nil
        let runtime = runtime
        let stopping = Task {
            await starting?.value
            await runtime.helper.stop()
        }
        helperStop = stopping
        return stopping
    }

    // MARK: quitting

    #if LEVERAGE_GUEST_REHEARSAL
    var privateAccountSession: String? { try? runtime.hostedAccount?.sessions.load() }
    func claimedPrivateGuestTask() async -> RehearsalTask? {
        guard let server = runtime.server as? RehearsalServer else { return nil }
        return await server.claimedTask
    }
    func stoppedPrivateGuestCleanly() async -> Bool {
        guard let server = runtime.server as? RehearsalServer else { return false }
        return await server.stoppedCleanly
    }
    #endif

    /// Before the app quits: the events tail ends and the helper is asked to
    /// stop, which stops the runs (PK-8). The owner stays signed in.

    func prepareToQuit() async {
        isQuitting = true
        let sharing = screens?.interactions
        let uploadDeadline = ContinuousClock.now + .seconds(2)
        sharing?.finish()
        #if LEVERAGE_GUEST_REHEARSAL
        await runtime.server.pauseForRelease()
        #endif
        await installer.prepareToQuit()
        if let lease = hostedLease { _ = try? runtime.hostedAccount?.checkpoint(lease, flush: true) }
        hostedCheck?.cancel()
        hostedRecovery?.cancel()
        leaseDeadline?.cancel()
        connectivity?.cancel()
        screens?.board.stop()
        screens?.feed.stop()
        await stopHelper().value
        // The workspace's PostgreSQL and services stop with the app.
        #if LEVERAGE_MANAGED_CANDIDATE || LEVERAGE_PUBLIC_RELEASE
        await runtime.server.pauseForRelease()
        #endif
        await sharing?.waitForDelivery(until: uploadDeadline)
    }
}
