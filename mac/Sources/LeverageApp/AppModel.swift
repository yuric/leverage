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
        case dockerMissing
        case dockerStarting
        case dockerNotStarting
        case imageMissing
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

    @ObservationIgnored private let runtime: any AppRuntime
    @ObservationIgnored private let makeOwnerAPI: @Sendable (URL, String?) -> any OwnerAPI
    @ObservationIgnored private let pollInterval: Duration
    @ObservationIgnored private let log = Log(component: "app")
    @ObservationIgnored private var apiURL: URL?
    @ObservationIgnored private var rawOwner: (any OwnerAPI)?
    @ObservationIgnored private var activeSessionGeneration: UUID?
    @ObservationIgnored private var helperStart: Task<Void, Never>?
    @ObservationIgnored private var helperStop: Task<Void, Never>?
    private(set) var offlineDeadline: Date?
    @ObservationIgnored private var hostedLease: HostedWorkspaceLease?
    @ObservationIgnored private var leaseDeadline: Task<Void, Never>?
    @ObservationIgnored private var connectivity: Task<Void, Never>?
    @ObservationIgnored private var checkingAccount = false
    @ObservationIgnored private var hostedCheck: Task<Void, Never>?
    @ObservationIgnored private let hostedCheckInterval: Duration
    @ObservationIgnored private let networkChanges: @Sendable () -> AsyncStream<Bool>
    @ObservationIgnored private var didLaunch = false
    @ObservationIgnored private var isQuitting = false

    /// `makeOwnerAPI` builds the owner's API for an address and a session
    /// token (nil before signing in); the app passes `OwnerClient`, tests a fake.
    init(
        runtime: any AppRuntime, makeOwnerAPI: @escaping @Sendable (URL, String?) -> any OwnerAPI,
        pollInterval: Duration = .milliseconds(500), hostedCheckInterval: Duration = .seconds(15 * 60),
        networkChanges: @escaping @Sendable () -> AsyncStream<Bool> = HostedNetworkMonitor.changes
    ) {
        self.runtime = runtime
        self.makeOwnerAPI = makeOwnerAPI
        self.pollInterval = pollInterval
        self.hostedCheckInterval = hostedCheckInterval
        self.networkChanges = networkChanges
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
        guard phase != .ready else { return }
        phase = .starting
        let state = await startServer()
        switch state {
        case .running(let url): await openSession(at: url)
        case .dockerMissing: phase = .dockerMissing
        case .dockerStarting: phase = .dockerStarting
        case .dockerNotStarting: phase = .dockerNotStarting
        case .imageMissing: phase = .imageMissing
        case .notStarted: phase = .servicesUnavailable
        case .databasePasswordsMissing: phase = .databasePasswordsMissing
        case .starting, .failed: phase = .serverFailed
        }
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
        case .starting: phase = .starting
        case .notStarted, .running, .failed, .databasePasswordsMissing: break
        }
    }

    // MARK: the session

    private func openSession(at url: URL) async {
        apiURL = url
        if let hosted = runtime.hostedAccount {
            do {
                if let access = try await hosted.restore(at: url, revoking: { [self] stale in
                    await runtime.helper.stop()
                    try await revokeLocal(stale, at: url)
                }) {
                    if access.offline {
                        _ = try await makeOwnerAPI(url, access.lease.localToken).systemHealth()
                        _ = try hosted.checkpoint(access.lease)
                    }
                    apply(access)
                    enterReady(url: url, token: access.lease.localToken)
                } else {
                    beginHostedSignIn(hosted, url: url)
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

    private func beginHostedSignIn(_ account: HostedAccountAccess, url: URL) {
        signIn = SignInModel(hosted: { [weak self] request in
            let access = try await account.signIn(request, at: url, revoking: { stale in
                guard let self else { throw CancellationError() }
                try await self.revokeLocal(stale, at: url)
            })
            self?.apply(access)
            return access.lease.localToken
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
        let raw = makeOwnerAPI(url, token)
        let generation = UUID()
        let guarded = SessionGuard(base: raw) { [weak self] in
            self?.sessionEnded(generation: generation)
        }
        let feed = EventFeed(owner: guarded)
        let health = HealthLineModel(owner: guarded, helper: runtime.helper, server: runtime.server)
        rawOwner = raw
        activeSessionGeneration = generation
        screens = ScreenContext(owner: guarded, feed: feed, health: health, runtime: runtime)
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

    private func apply(_ access: HostedWorkspaceAccess) {
        hostedLease = access.lease
        offlineDeadline = access.offline ? access.lease.expiresAt : nil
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
                    let (observed, remaining) = try account.checkpoint(lease)
                    self?.hostedLease = observed
                    try await Task.sleep(for: .seconds(min(remaining, 60)))
                } catch is CancellationError {
                    return
                } catch {
                    self?.endHostedSession(generation: generation, error: error)
                    return
                }
            }
        }
    }

    private var nextHostedCheck: Duration {
        offlineDeadline == nil ? hostedCheckInterval : min(hostedCheckInterval, .seconds(60))
    }

    private func checkHostedAccount(_ account: HostedAccountAccess, url: URL, generation: UUID) async {
        guard activeSessionGeneration == generation, !checkingAccount else { return }
        checkingAccount = true
        defer { if activeSessionGeneration == generation { checkingAccount = false } }
        do {
            guard let access = try await account.restore(at: url, revoking: { try await self.revokeLocal($0, at: url) }) else { throw HostedSessionError.rejected }
            guard activeSessionGeneration == generation else { return }
            let replaced = hostedLease?.localToken != access.lease.localToken
            apply(access)
            if replaced {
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

    private func endHostedSession(generation: UUID, error: any Error) {
        guard generation == activeSessionGeneration else { return }
        let raw = rawOwner
        sessionEnded(generation: generation)
        signIn?.reportFailure(error)
        if let account = runtime.hostedAccount, let url = apiURL {
            Task { try? await account.finishRevocation { try await self.revokeLocal($0, at: url) } }
        } else {
            Task { _ = try? await raw?.signOut(key: IdempotencyKey()) }
        }
    }

    private func revokeLocal(_ bearer: String, at url: URL) async throws {
        _ = try await makeOwnerAPI(url, bearer).signOut(key: IdempotencyKey()).completedResult()
    }

    /// Sign out in the app menu (MA-6): ends the session on the server when
    /// it can be reached, and here either way.
    func signOut() async {
        guard phase == .ready, let raw = rawOwner, let generation = activeSessionGeneration else { return }
        let account = runtime.hostedAccount
        let token = try? account?.sessions.load()
        try? account?.sessions.clear()
        sessionEnded(generation: generation)
        if let account, let url = apiURL {
            async let local: Void? = try? account.finishRevocation { try await self.revokeLocal($0, at: url) }
            if let token { try? await account.client.revoke(token) }
            _ = await local
        } else {
            _ = try? await raw.signOut(key: IdempotencyKey())
        }
    }

    /// The session is over, by Sign out or by a 401 from any call: forget it,
    /// stop what ran for it and show Sign in. Does nothing twice.
    private func sessionEnded(generation: UUID) {
        guard phase == .ready, activeSessionGeneration == generation, let url = apiURL else { return }
        activeSessionGeneration = nil
        hostedCheck?.cancel()
        hostedCheck = nil
        leaseDeadline?.cancel()
        connectivity?.cancel()
        checkingAccount = false
        hostedLease = nil
        offlineDeadline = nil
        runtime.hostedAccount?.beginRevocation()
        screens?.feed.stop()
        screens = nil
        rawOwner = nil
        try? runtime.sessions.clear()
        stopHelper()
        if let hosted = runtime.hostedAccount {
            beginHostedSignIn(hosted, url: url)
        } else {
            beginSignIn(mode: .signIn, api: makeOwnerAPI(url, nil), url: url)
        }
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

    /// Before the app quits: the events tail ends and the helper is asked to
    /// stop, which stops the runs (PK-8). The owner stays signed in.
    func prepareToQuit() async {
        isQuitting = true
        if let lease = hostedLease { _ = try? runtime.hostedAccount?.checkpoint(lease) }
        hostedCheck?.cancel()
        leaseDeadline?.cancel()
        connectivity?.cancel()
        screens?.feed.stop()
        await stopHelper().value
    }
}
