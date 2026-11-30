import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// A wall time paired with the sleep-inclusive monotonic clock of the current boot.
fileprivate struct HostedLeaseClock: Codable, Sendable {
    let boot: UUID
    let wall: Date
    let uptime: TimeInterval

    static let bootID: UUID = {
        #if canImport(Darwin)
        var buffer = [UInt8](repeating: 0, count: 64)
        var size = buffer.count
        let status = buffer.withUnsafeMutableBytes { sysctlbyname("kern.bootsessionuuid", $0.baseAddress, &size, nil, 0) }
        if status == 0, let id = UUID(uuidString: String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)) {
            return id
        }
        #endif
        return UUID()
    }()

    #if canImport(Darwin)
    private static let scale: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1e9
    }()
    static func elapsed() -> TimeInterval { Double(mach_continuous_time()) * scale }
    #else
    private static let origin = ContinuousClock.now
    static func elapsed() -> TimeInterval {
        let span = origin.duration(to: .now).components
        return Double(span.seconds) + Double(span.attoseconds) / 1e18
    }
    #endif
}

/// A local bearer and its device-local validation clock share one atomic Keychain item.
public struct HostedWorkspaceLease: Codable, Sendable, HidesToken {
    public let accountID: UUID
    public let localToken: String
    public let validatedAt: Date
    public let expiresAt: Date
    public fileprivate(set) var lastSeen: Date
    public fileprivate(set) var pendingRevocation: Bool? = nil
    fileprivate var clock: HostedLeaseClock? = nil
    fileprivate var pendingClockPause: Bool? = nil
    public var fieldsWithoutToken: [(String, String)] { [] }

    init(accountID: UUID, localToken: String, validatedAt: Date, expiresAt: Date, lastSeen: Date,
         pendingRevocation: Bool? = nil) {
        self.accountID = accountID
        self.localToken = localToken
        self.validatedAt = validatedAt
        self.expiresAt = expiresAt
        self.lastSeen = lastSeen
        self.pendingRevocation = pendingRevocation
    }
}

public struct HostedWorkspaceAccess: Sendable {
    public let lease: HostedWorkspaceLease
    public let offline: Bool
}

@MainActor
public final class HostedAccountAccess {
    private static let maximumAge: TimeInterval = 7 * 24 * 60 * 60
    private static let clockTolerance: TimeInterval = 5
    public let client: HostedSessionClient
    public let sessions: any SessionStoring
    private let leases: any SessionStoring
    private let now: @Sendable () -> Date
    private let elapsed: @Sendable () -> TimeInterval
    private let boot: UUID
    private var generation = UUID()
    private var pendingTokens: Set<String> = []
    private var clockReportInFlight = false
    private var acknowledgedClockPause: String?

    public nonisolated convenience init(client: HostedSessionClient = .init(), sessions: any SessionStoring,
                                       leases: any SessionStoring) {
        self.init(client: client, sessions: sessions, leases: leases, now: { Date() },
                  elapsed: HostedLeaseClock.elapsed, boot: HostedLeaseClock.bootID)
    }

    nonisolated init(client: HostedSessionClient, sessions: any SessionStoring, leases: any SessionStoring,
                     now: @escaping @Sendable () -> Date, elapsed: @escaping @Sendable () -> TimeInterval,
                     boot: UUID = UUID()) {
        self.client = client
        self.sessions = sessions
        self.leases = leases
        self.now = now
        self.elapsed = elapsed
        self.boot = boot
    }

    private func loadLease() throws -> HostedWorkspaceLease? {
        guard let stored = try leases.load() else { return nil }
        return try JSONDecoder().decode(HostedWorkspaceLease.self, from: Data(stored.utf8))
    }

    private func save(_ lease: HostedWorkspaceLease) throws {
        try leases.save(String(decoding: JSONEncoder().encode(lease), as: UTF8.self))
    }

    /// A wall-clock step on either side pauses access without changing its deadline.
    public func checkpoint(_ previous: HostedWorkspaceLease) throws -> (HostedWorkspaceLease, TimeInterval) {
        guard let lease = try loadLease(), lease.pendingRevocation != true, !pendingTokens.contains(lease.localToken),
              lease.accountID == previous.accountID, lease.localToken == previous.localToken else {
            throw HostedSessionError.onlineRequired
        }
        let (observed, remaining) = try observe(lease)
        guard remaining > 0 else {
            beginRevocation()
            throw HostedSessionError.onlineRequired
        }
        try save(observed)
        return (observed, remaining)
    }

    private func observe(_ previous: HostedWorkspaceLease) throws -> (lease: HostedWorkspaceLease, remaining: TimeInterval) {
        guard previous.validatedAt <= previous.lastSeen, previous.expiresAt > previous.validatedAt,
              previous.expiresAt <= previous.validatedAt.addingTimeInterval(Self.maximumAge) else {
            throw HostedSessionError.onlineRequired
        }
        var lease = previous
        let clock = lease.clock.flatMap { $0.boot == boot ? $0 : nil } ?? currentClock()
        let projected = try time(using: clock)
        guard projected >= lease.lastSeen.addingTimeInterval(-Self.clockTolerance) else {
            throw HostedSessionError.clockPaused
        }
        lease.clock = clock
        lease.lastSeen = max(projected, lease.lastSeen)
        return (lease, lease.expiresAt.timeIntervalSince(lease.lastSeen))
    }

    private func projectedTime(using clock: HostedLeaseClock) -> Date? {
        let uptime = elapsed() - clock.uptime
        guard uptime >= 0 else { return nil }
        return clock.wall.addingTimeInterval(uptime)
    }

    private func time(using clock: HostedLeaseClock) throws -> Date {
        guard let projected = projectedTime(using: clock),
              abs(now().timeIntervalSince(projected)) <= Self.clockTolerance else {
            throw HostedSessionError.clockPaused
        }
        return projected
    }

    private func check(_ expected: UUID) throws {
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
    }

    /// Keep the device API locked even if Docker has not seen the Mac's wall-clock step.
    public func pauseForClock(at url: URL) async {
        guard let lease = try? loadLease(), lease.pendingRevocation != true else { return }
        do { _ = try observe(lease) }
        catch HostedSessionError.clockPaused { try? await reportClock(true, for: lease, at: url) }
        catch { return }
    }

    private func reportClock(_ paused: Bool, for lease: HostedWorkspaceLease, at url: URL) async throws {
        guard !clockReportInFlight else { throw HostedSessionError.clockPaused }
        if paused, acknowledgedClockPause == lease.localToken { return }
        clockReportInFlight = true
        defer { clockReportInFlight = false }
        let expected = generation
        if paused, lease.pendingClockPause != true {
            var pending = lease
            pending.pendingClockPause = true
            try save(pending)
        }
        if !paused { acknowledgedClockPause = nil }
        try await client.setClockPaused(paused, at: url, token: lease.localToken)
        try check(expected)
        if paused {
            acknowledgedClockPause = lease.localToken
        } else if let current = try loadLease(), current.localToken == lease.localToken {
            let (observed, remaining) = try observe(current)
            guard remaining > 0 else { throw HostedSessionError.onlineRequired }
            var resumed = observed
            resumed.pendingClockPause = nil
            try save(resumed)
        }
    }

    /// Keep an unusable record until loopback acknowledges the lock. A failed call
    /// is retried on the next launch or sign-in, including after the native bearer ended.
    public func beginRevocation() {
        generation = UUID()
        guard var lease = try? loadLease() else { return }
        pendingTokens.insert(lease.localToken)
        lease.pendingRevocation = true
        try? save(lease)
    }

    public typealias Revoker = @MainActor (String) async throws -> Void

    public func finishRevocation(using revoke: Revoker) async throws {
        if let pending = try loadLease(), pending.pendingRevocation == true {
            pendingTokens.insert(pending.localToken)
        }
        for token in pendingTokens { try await revokeKnown(token, using: revoke) }
    }

    private func revokeKnown(_ token: String, using revoke: Revoker) async throws {
        do { try await revoke(token) }
        catch let error as TransportError where error.code == .unauthenticated {
            // Scoped sign-out looks up the row even when its lease is inactive.
        }
        try clearConfirmed(token)
    }

    private func clearConfirmed(_ token: String) throws {
        if let current = try loadLease(), current.localToken == token { try leases.clear() }
        pendingTokens.remove(token)
    }

    public func restore(
        at url: URL, localPassword: String? = nil, revoking: @escaping Revoker
    ) async throws -> HostedWorkspaceAccess? {
        try await finishRevocation(using: revoking)
        guard let token = try sessions.load() else {
            beginRevocation()
            try await finishRevocation(using: revoking)
            return nil
        }
        var prior = try loadLease()
        let observed: (lease: HostedWorkspaceLease, remaining: TimeInterval)?
        var expired: Bool
        do {
            observed = try prior.map(observe)
            expired = observed.map { $0.remaining <= 0 } ?? false
        } catch HostedSessionError.clockPaused {
            // A skewed anchor still gates offline use. An online exchange can replace it.
            observed = nil
            if let prior, let clock = prior.clock, clock.boot == boot, let projected = projectedTime(using: clock) {
                expired = projected >= prior.expiresAt
            } else {
                expired = false
            }
        }
        if let sampled = observed?.lease, !expired, prior?.clock?.boot != boot {
            try save(sampled)
            prior = sampled
        }
        if expired, prior?.clock?.boot == boot {
            beginRevocation()
            try await finishRevocation(using: revoking)
            prior = nil
        }
        var expected = generation
        if let lease = prior, observed != nil, !expired, lease.pendingClockPause == true {
            // Clear the device pause offline only once the cached clocks agree.
            // A device whose clock is still skewed needs the online renewal below.
            do {
                try await reportClock(false, for: lease, at: url)
                prior = try loadLease()
            } catch let failure as TransportError where failure.code == .unauthenticated {
                try check(expected)
                // This scoped request can also prove that the stored row is gone.
                try clearConfirmed(lease.localToken)
                prior = nil
            } catch {
                try check(expected)
            }
        }
        let clock = observed?.lease.clock ?? currentClock()
        let started = try time(using: clock)
        do {
            let user = try await client.validate(token)
            if let prior, prior.accountID != user.id { throw HostedSessionError.invalidResponse }
            try check(expected)
            var renewed: OwnerSession?
            if !expired, let prior {
                do {
                    renewed = try await client.exchange(token, at: url, renewing: prior.localToken, localPassword: localPassword)
                } catch HostedSessionError.deviceSessionExpired {
                    try check(expected)
                    expired = true
                }
            }
            if expired, prior != nil {
                beginRevocation()
                expected = generation
                try await finishRevocation(using: revoking)
                try check(expected)
                prior = nil
            }
            let local: OwnerSession
            if let renewed {
                local = renewed
            } else {
                local = try await client.exchange(token, at: url, localPassword: localPassword)
            }
            let access: HostedWorkspaceAccess
            do {
                try check(expected)
                let pendingClockPause = try loadLease()?.pendingClockPause
                access = try accept(accountID: user.id, local: local, started: started, clock: clock,
                    pendingClockPause: pendingClockPause)
            } catch {
                if local.sessionToken != prior?.localToken {
                    await discardIssued(local, accountID: user.id, generation: expected, revoking: revoking)
                }
                throw error
            }
            if access.lease.pendingClockPause == true {
                try await reportClock(false, for: access.lease, at: url)
            }
            return access
        } catch {
            try check(expected)
            if error as? HostedSessionError == .rejected {
                beginRevocation()
                try? sessions.clear()
            } else if !expired, let prior, error as? HostedSessionError != .clockPaused {
                guard prior.pendingClockPause != true else { throw HostedSessionError.clockPaused }
                let (lease, _) = try checkpoint(prior)
                return HostedWorkspaceAccess(lease: lease, offline: true)
            } else if expired, error as? HostedSessionError != .clockPaused {
                throw HostedSessionError.onlineRequired
            }
            throw error
        }
    }

    public func signIn(_ request: SignInRequest, at url: URL, revoking: @escaping Revoker) async throws -> HostedWorkspaceAccess {
        beginRevocation()
        try await finishRevocation(using: revoking)
        let expected = generation
        let clock = currentClock()
        let started = clock.wall
        let login = try await client.signIn(request)
        do {
            let local: OwnerSession
            do {
                local = try await client.exchange(login.token, at: url)
            } catch HostedSessionError.localPasswordRequired {
                try check(expected)
                try sessions.save(login.token)
                throw HostedSessionError.localPasswordRequired
            }
            do {
                try check(expected)
                try sessions.save(login.token)
                return try accept(accountID: login.user.id, local: local, started: started, clock: clock)
            } catch {
                await discardIssued(local, accountID: login.user.id, generation: expected, revoking: revoking)
                throw error
            }
        } catch HostedSessionError.localPasswordRequired {
            throw HostedSessionError.localPasswordRequired
        } catch {
            if (try? sessions.load()) == login.token { try? sessions.clear() }
            await Task { try? await client.revoke(login.token) }.value
            throw error
        }
    }

    /// Even a cancelled task or a failed Keychain write can have received a real bearer.
    /// Revoke it independently of the failed attempt and retain the cleanup if storage permits.
    private func discardIssued(
        _ local: OwnerSession, accountID: UUID, generation expected: UUID, revoking: @escaping Revoker
    ) async {
        let wall = now()
        pendingTokens.insert(local.sessionToken)
        if generation == expected || (try? loadLease()) == nil {
            let pending = HostedWorkspaceLease(accountID: accountID, localToken: local.sessionToken,
                validatedAt: wall, expiresAt: wall, lastSeen: wall, pendingRevocation: true)
            try? save(pending)
        }
        await Task { try? await revokeKnown(local.sessionToken, using: revoking) }.value
    }

    private func currentClock() -> HostedLeaseClock {
        HostedLeaseClock(boot: boot, wall: now(), uptime: elapsed())
    }

    private func accept(
        accountID: UUID, local: OwnerSession, started: Date, clock: HostedLeaseClock, pendingClockPause: Bool? = nil
    ) throws -> HostedWorkspaceAccess {
        let wall = try time(using: clock)
        let anchor = currentClock()
        let correction = min(0, anchor.wall.timeIntervalSince(wall))
        let validated = min(started, wall).addingTimeInterval(correction)
        guard let serverExpiry = local.expiresAt else { throw HostedSessionError.invalidResponse }
        let expiry = min(serverExpiry, validated.addingTimeInterval(Self.maximumAge))
        guard expiry > anchor.wall else { throw HostedSessionError.invalidResponse }
        var lease = HostedWorkspaceLease(accountID: accountID, localToken: local.sessionToken,
            validatedAt: validated, expiresAt: expiry, lastSeen: anchor.wall)
        lease.clock = anchor
        lease.pendingClockPause = pendingClockPause
        try save(lease)
        return HostedWorkspaceAccess(lease: lease, offline: false)
    }
}
