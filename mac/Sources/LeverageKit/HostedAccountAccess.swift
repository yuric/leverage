import Foundation

/// A local bearer and its device-local validation clock share one atomic Keychain item.
public struct HostedWorkspaceLease: Codable, Sendable, HidesToken {
    public let accountID: UUID
    public let localToken: String
    public let validatedAt: Date
    public let expiresAt: Date
    public fileprivate(set) var lastSeen: Date
    public fileprivate(set) var pendingRevocation: Bool? = nil
    public var fieldsWithoutToken: [(String, String)] { [] }
}

public struct HostedWorkspaceAccess: Sendable {
    public let lease: HostedWorkspaceLease
    public let offline: Bool
}

@MainActor
public final class HostedAccountAccess {
    private static let maximumAge: TimeInterval = 7 * 24 * 60 * 60
    public let client: HostedSessionClient
    public let sessions: any SessionStoring
    private let leases: any SessionStoring
    private let now: @Sendable () -> Date
    private let elapsed: @Sendable () -> TimeInterval
    private var anchorDate: Date
    private var anchorTime: TimeInterval
    private var generation = UUID()

    public nonisolated convenience init(client: HostedSessionClient = .init(), sessions: any SessionStoring,
                                       leases: any SessionStoring) {
        let origin = ContinuousClock.now
        self.init(client: client, sessions: sessions, leases: leases, now: { Date() }, elapsed: {
            let span = origin.duration(to: .now).components
            return Double(span.seconds) + Double(span.attoseconds) / 1e18
        })
    }

    nonisolated init(client: HostedSessionClient, sessions: any SessionStoring, leases: any SessionStoring,
                     now: @escaping @Sendable () -> Date, elapsed: @escaping @Sendable () -> TimeInterval) {
        self.client = client
        self.sessions = sessions
        self.leases = leases
        self.now = now
        self.elapsed = elapsed
        anchorDate = now()
        anchorTime = elapsed()
    }

    private func loadLease() throws -> HostedWorkspaceLease? {
        guard let stored = try leases.load() else { return nil }
        return try JSONDecoder().decode(HostedWorkspaceLease.self, from: Data(stored.utf8))
    }

    private func save(_ lease: HostedWorkspaceLease) throws {
        try leases.save(String(decoding: JSONEncoder().encode(lease), as: UTF8.self))
    }

    /// Mark the last time this device observed, including elapsed sleep. A backward clock,
    /// an expired deadline, or a corrupt interval requires new online proof.
    public func checkpoint(_ previous: HostedWorkspaceLease) throws -> (HostedWorkspaceLease, TimeInterval) {
        guard var lease = try loadLease(), lease.pendingRevocation != true,
              lease.accountID == previous.accountID, lease.localToken == previous.localToken else {
            throw HostedSessionError.onlineRequired
        }
        let wall = now()
        let projected = anchorDate.addingTimeInterval(elapsed() - anchorTime)
        let observation = max(wall, projected)
        guard wall >= lease.lastSeen,
              wall >= projected.addingTimeInterval(-1), lease.validatedAt <= lease.lastSeen,
              lease.expiresAt <= lease.validatedAt.addingTimeInterval(Self.maximumAge),
              lease.expiresAt > observation else {
            beginRevocation()
            throw HostedSessionError.onlineRequired
        }
        lease.lastSeen = wall
        try save(lease)
        return (lease, lease.expiresAt.timeIntervalSince(observation))
    }

    private func check(_ expected: UUID) throws {
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
    }

    /// Keep an unusable record until loopback acknowledges the lock. A failed call
    /// is retried on the next launch or sign-in, including after the native bearer ended.
    public func beginRevocation() {
        generation = UUID()
        guard var lease = try? loadLease() else { return }
        lease.pendingRevocation = true
        do { try save(lease) } catch { try? leases.clear() }
    }

    public typealias Revoker = @MainActor (String) async throws -> Void

    public func finishRevocation(using revoke: Revoker) async throws {
        guard let pending = try loadLease(), pending.pendingRevocation == true else { return }
        do { try await revoke(pending.localToken) }
        catch let error as TransportError where error.code == .unauthenticated {
            // The workspace already rejects this bearer.
        }
        if let current = try loadLease(), current.pendingRevocation == true, current.localToken == pending.localToken {
            try leases.clear()
        }
    }

    public func restore(at url: URL, revoking: Revoker) async throws -> HostedWorkspaceAccess? {
        try await finishRevocation(using: revoking)
        guard let token = try sessions.load() else {
            beginRevocation()
            try await finishRevocation(using: revoking)
            return nil
        }
        let prior = try loadLease()
        let expected = generation
        let started = now()
        do {
            let user = try await client.validate(token)
            if let prior, prior.accountID != user.id { throw HostedSessionError.rejected }
            let local = try await client.exchange(token, at: url, renewing: prior?.localToken)
            try check(expected)
            return try accept(accountID: user.id, local: local, started: started)
        } catch {
            try check(expected)
            let outage = (error as? URLError).map(HTTPTransport.isTransient) == true
                || error as? HostedSessionError == .unavailable
            if outage, let prior {
                let (lease, _) = try checkpoint(prior)
                return HostedWorkspaceAccess(lease: lease, offline: true)
            }
            beginRevocation()
            if error as? HostedSessionError == .rejected { try? sessions.clear() }
            throw error
        }
    }

    public func signIn(_ request: SignInRequest, at url: URL, revoking: Revoker) async throws -> HostedWorkspaceAccess {
        beginRevocation()
        try await finishRevocation(using: revoking)
        let expected = generation
        let started = now()
        let login = try await client.signIn(request)
        do {
            let local = try await client.exchange(login.token, at: url)
            try check(expected)
            try sessions.save(login.token)
            return try accept(accountID: login.user.id, local: local, started: started)
        } catch {
            try? await client.revoke(login.token)
            throw error
        }
    }

    private func accept(accountID: UUID, local: OwnerSession, started: Date) throws -> HostedWorkspaceAccess {
        let wall = now()
        let upperBound = min(started, wall).addingTimeInterval(Self.maximumAge)
        guard let serverExpiry = local.expiresAt, serverExpiry > wall else { throw HostedSessionError.invalidResponse }
        let lease = HostedWorkspaceLease(accountID: accountID, localToken: local.sessionToken,
            validatedAt: min(started, wall), expiresAt: min(serverExpiry, upperBound), lastSeen: wall)
        try save(lease)
        anchorDate = wall
        anchorTime = elapsed()
        return HostedWorkspaceAccess(lease: lease, offline: false)
    }
}
