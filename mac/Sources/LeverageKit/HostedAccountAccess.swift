import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// A wall time paired with the sleep-inclusive monotonic clock of the current boot.
struct HostedLeaseClock: Codable, Sendable {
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
        // An unavailable boot identifier limits elapsed comparisons to this process.
        return UUID()
    }()

    #if canImport(Darwin)
    private static let scale: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1e9
    }()
    // Continuous time keeps advancing during Mac sleep or app suspension.
    static func elapsed() -> TimeInterval { Double(mach_continuous_time()) * scale }
    #else
    private static let origin = ContinuousClock.now
    static func elapsed() -> TimeInterval {
        let span = origin.duration(to: .now).components
        return Double(span.seconds) + Double(span.attoseconds) / 1e18
    }
    #endif
}

/// The local bearer, original expiry, and remaining budget share one atomic Keychain item.
public struct HostedWorkspaceLease: Codable, Sendable, HidesToken {
    public let accountID: UUID
    public let localToken: String
    public let validatedAt: Date
    public let expiresAt: Date
    public fileprivate(set) var lastSeen: Date
    public fileprivate(set) var pendingRevocation: Bool? = nil
    fileprivate var clock: HostedLeaseClock? = nil
    fileprivate var remaining: TimeInterval? = nil
    public var fieldsWithoutToken: [(String, String)] { [] }

    public var offlineDeadline: Date {
        guard let clock, let remaining else { return expiresAt }
        return min(expiresAt, clock.wall.addingTimeInterval(remaining))
    }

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
    private static let checkpointInterval: TimeInterval = 60
    public let client: HostedSessionClient
    public let sessions: any SessionStoring
    private let leases: any SessionStoring
    private let now: @Sendable () -> Date
    private let elapsed: @Sendable () -> TimeInterval
    private let boot: UUID
    private var generation = UUID()
    private var pendingTokens: Set<String> = []
    private var latestObservation: HostedWorkspaceLease?
    /// The folder of revocation markers in the support folder: one empty
    /// file per lease whose revocation has begun, named by the SHA-256 of
    /// its local token, so it holds no secret. Nil keeps none.
    private let markers: URL?
    /// A revocation began that neither a marker nor the Keychain could
    /// record: no lease is reopened offline by this process until a new
    /// sign-in replaces it.
    private var unrecordedRevocation = false

    public nonisolated convenience init(client: HostedSessionClient = .init(), sessions: any SessionStoring,
                                       leases: any SessionStoring, revocationMarkers: URL? = nil) {
        self.init(client: client, sessions: sessions, leases: leases, now: { Date() },
                  elapsed: HostedLeaseClock.elapsed, boot: HostedLeaseClock.bootID,
                  revocationMarkers: revocationMarkers)
    }

    nonisolated init(client: HostedSessionClient, sessions: any SessionStoring, leases: any SessionStoring,
                     now: @escaping @Sendable () -> Date, elapsed: @escaping @Sendable () -> TimeInterval,
                     boot: UUID = UUID(), revocationMarkers: URL? = nil) {
        self.client = client
        self.sessions = sessions
        self.leases = leases
        self.now = now
        self.elapsed = elapsed
        self.boot = boot
        self.markers = revocationMarkers
    }

    private func loadLease() throws -> HostedWorkspaceLease? {
        guard let stored = try leases.load() else { return nil }
        return try JSONDecoder().decode(HostedWorkspaceLease.self, from: Data(stored.utf8))
    }

    /// An unavailable release service can use the signed-in owner's existing allowance.
    public func offlineReleaseDeadline() -> Date? {
        guard let lease = try? loadLease(), let (observed, _) = try? checkpoint(lease) else { return nil }
        return observed.offlineDeadline
    }

    private func save(_ lease: HostedWorkspaceLease) throws {
        try leases.save(String(decoding: JSONEncoder().encode(lease), as: UTF8.self))
    }

    // MARK: revocation markers

    // A sign-out marks the lease in the Keychain, and that write can fail
    // as the Keychain can. So the revocation is also recorded outside it,
    // in the support folder, before anything else that can fail: a lease
    // with a marker is never reopened offline, by this instance or by the
    // next launch's, until the device API acknowledges the sign-out or a
    // new sign-in replaces the lease.

    private func marker(_ token: String) -> URL? {
        markers?.appendingPathComponent(SHA256Hasher.hex(Data(token.utf8)))
    }

    /// Writes the marker of `token`; answers whether it is there.
    private func mark(_ token: String) -> Bool {
        guard let folder = markers, let file = marker(token) else { return false }
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return false
        }
        if (try? isMarked(token)) == true { return true }
        return FileManager.default.createFile(
            atPath: file.path, contents: Data(), attributes: [.posixPermissions: 0o600])
    }

    /// Whether `token` has a marker. Only a missing marker, or a missing
    /// folder of markers, is no marker: any other failure to look, such as
    /// a folder that cannot be searched, is thrown, so that no caller
    /// takes it for one.
    private func isMarked(_ token: String) throws -> Bool {
        guard let file = marker(token) else { return false }
        do {
            _ = try FileManager.default.attributesOfItem(atPath: file.path)
            return true
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return false
        }
    }

    private func unmark(_ token: String) {
        guard let file = marker(token) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    private func unmarkAll() {
        guard let folder = markers,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
    }

    /// Account for elapsed time while the app is open, including while idle.
    /// Flush the latest sample before a clean quit.
    public func checkpoint(
        _ previous: HostedWorkspaceLease, flush: Bool = false
    ) throws -> (HostedWorkspaceLease, TimeInterval) {
        guard !unrecordedRevocation, let lease = try loadLease(), lease.pendingRevocation != true,
              !pendingTokens.contains(lease.localToken),
              // A marker that cannot be looked for may be there.
              (try? isMarked(lease.localToken)) == false,
              lease.accountID == previous.accountID, lease.localToken == previous.localToken else {
            throw HostedSessionError.onlineRequired
        }
        let (observed, remaining) = try observe(lease, flush: flush)
        guard remaining > 0 else {
            beginRevocation()
            throw HostedSessionError.onlineRequired
        }
        return (observed, remaining)
    }

    private func observe(
        _ stored: HostedWorkspaceLease, flush: Bool = false
    ) throws -> (lease: HostedWorkspaceLease, remaining: TimeInterval) {
        guard stored.validatedAt <= stored.lastSeen, stored.expiresAt > stored.validatedAt,
              stored.expiresAt <= stored.validatedAt.addingTimeInterval(Self.maximumAge) else {
            throw HostedSessionError.onlineRequired
        }

        let current = currentClock()
        // The latest sample accounts for wall-clock steps between durable checkpoints.
        let previous = latestObservation.flatMap {
            $0.localToken == stored.localToken && $0.validatedAt == stored.validatedAt ? $0 : nil
        } ?? stored
        let wallRemaining = stored.expiresAt.timeIntervalSince(current.wall)
        let remaining: TimeInterval
        if let budget = previous.remaining, let anchor = previous.clock {
            let wallDelta = current.wall.timeIntervalSince(anchor.wall)
            let uptimeDelta = current.boot == anchor.boot ? current.uptime - anchor.uptime : 0
            remaining = max(0, min(wallRemaining, budget - max(0, wallDelta, uptimeDelta)))
        } else {
            // The earlier cache has no budget checkpoint. Preserve its expiry.
            remaining = max(0, min(Self.maximumAge, wallRemaining))
        }

        var observed = stored
        observed.clock = current
        observed.remaining = remaining
        observed.lastSeen = max(previous.lastSeen, current.wall)
        if remaining == 0 { observed.pendingRevocation = true }
        latestObservation = observed
        if flush || stored.remaining == nil || stored.clock?.boot != current.boot ||
            (stored.remaining ?? 0) - remaining >= Self.checkpointInterval ||
            (remaining == 0 && stored.remaining != 0) {
            try save(observed)
        }
        return (observed, remaining)
    }

    private func check(_ expected: UUID) throws {
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
    }

    /// Keep an unusable record until loopback acknowledges the lock. A failed call
    /// is retried on the next launch or sign-in, including after the native bearer ended.
    /// The active lease's token is queued from memory, and its revocation
    /// marker written, before any Keychain read, so a read or write that
    /// fails still revokes it, also after a restart; the lease is then
    /// marked from the stored record, or from the one in memory when it
    /// cannot be read.
    ///
    /// Answers whether the revocation is recorded where the next launch
    /// finds it: a marker, or the Keychain's mark. When neither could be
    /// written the caller is told so, and this process reopens no lease
    /// offline until a new sign-in replaces it.
    @discardableResult
    public func beginRevocation() -> Bool {
        generation = UUID()
        var recorded = false
        if let active = latestObservation {
            recorded = mark(active.localToken)
            pendingTokens.insert(active.localToken)
        }
        let stored: HostedWorkspaceLease?
        do {
            stored = try loadLease()
        } catch {
            if var active = latestObservation {
                if active.pendingRevocation == true { return true }
                active.pendingRevocation = true
                if (try? save(active)) != nil { recorded = true }
            }
            return unrecorded(unless: recorded)
        }
        // With no lease there is nothing to reopen.
        guard var lease = stored else { return true }
        if mark(lease.localToken) { recorded = true }
        pendingTokens.insert(lease.localToken)
        guard lease.pendingRevocation != true else { return true }
        lease.pendingRevocation = true
        if (try? save(lease)) != nil { recorded = true }
        return unrecorded(unless: recorded)
    }

    private func unrecorded(unless recorded: Bool) -> Bool {
        if !recorded { unrecordedRevocation = true }
        return recorded
    }

    /// Deletes the signed-in hosted account with its current password (FR-086).
    /// On success, and when the account service has already ended the session,
    /// the Keychain session is gone and this Mac's offline access is marked
    /// for revocation: the caller finishes it with `finishRevocation`, as
    /// sign-out does. The workspace and its data stay on the Mac. Any other
    /// refusal leaves every credential in place.
    public func deleteAccount(password: String) async throws {
        guard let token = try sessions.load() else { throw HostedSessionError.rejected }
        do {
            try await client.deleteAccount(token, password: password)
        } catch HostedSessionError.rejected {
            beginRevocation()
            try? sessions.clear()
            throw HostedSessionError.rejected
        }
        beginRevocation()
        try? sessions.clear()
    }

    public typealias Revoker = @MainActor (String) async throws -> Void

    /// Revokes every queued token, and the stored one marked for revocation,
    /// in the Keychain or by its marker. A token stays queued until the
    /// device API acknowledges it; a stored record that cannot be read does
    /// not hold back the queued ones.
    public func finishRevocation(using revoke: Revoker) async throws {
        var readFailure: (any Error)?
        do {
            if let pending = try loadLease(),
               pending.pendingRevocation == true || (try? isMarked(pending.localToken)) == true {
                pendingTokens.insert(pending.localToken)
            }
        } catch {
            readFailure = error
        }
        for token in pendingTokens { try await revokeKnown(token, using: revoke) }
        if let readFailure { throw readFailure }
    }

    private func revokeKnown(_ token: String, using revoke: Revoker) async throws {
        do { try await revoke(token) }
        catch let error as TransportError where error.code == .unauthenticated {
            // Scoped sign-out looks up the row even when its lease is inactive.
        }
        try clearConfirmed(token)
    }

    private func clearConfirmed(_ token: String) throws {
        if let current = try loadLease(), current.localToken == token {
            try leases.clear()
            latestObservation = nil
        }
        unmark(token)
        pendingTokens.remove(token)
    }

    public func restore(
        at url: URL, localPassword: String? = nil, revoking: @escaping Revoker
    ) async throws -> HostedWorkspaceAccess? {
        var expired = try loadLease()?.remaining == 0
        try await finishRevocation(using: revoking)
        guard let token = try sessions.load() else {
            beginRevocation()
            try await finishRevocation(using: revoking)
            return nil
        }
        var prior = try loadLease()
        if let lease = prior, try observe(lease).remaining <= 0 {
            expired = true
            beginRevocation()
            try await finishRevocation(using: revoking)
            prior = nil
        }
        var expected = generation
        let clock = currentClock()
        // The hosted session is of another account than the lease's.
        var mismatched = false
        do {
            let user = try await client.validate(token)
            // That session is never this workspace's.
            if let prior, prior.accountID != user.id {
                mismatched = true
                throw HostedSessionError.wrongOwner
            }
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
            do {
                try check(expected)
                return try accept(accountID: user.id, local: local, started: clock)
            } catch {
                if local.sessionToken != prior?.localToken {
                    await discardIssued(local, accountID: user.id, generation: expected, revoking: revoking)
                }
                throw error
            }
        } catch {
            try check(expected)
            if error as? HostedSessionError == .rejected {
                beginRevocation()
                try? sessions.clear()
            } else if mismatched {
                // Never opened offline either: the owner is signed out of
                // the other account's session. The lease is left to its
                // own account.
                try? sessions.clear()
                await Task { try? await client.revoke(token) }.value
            } else if !expired, let prior {
                let (lease, _) = try checkpoint(prior)
                return HostedWorkspaceAccess(lease: lease, offline: true)
            } else if expired {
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
                return try accept(accountID: login.user.id, local: local, started: clock)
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
        accountID: UUID, local: OwnerSession, started: HostedLeaseClock
    ) throws -> HostedWorkspaceAccess {
        // The device API states an expiry and enforces it by its own clock.
        // The Mac's budget is measured by the Mac's clocks alone: taking the
        // server's wall expiry would shorten the lease by however far the two
        // clocks disagree, and refuse a fresh grant once they are a lease apart.
        guard local.expiresAt != nil else { throw HostedSessionError.invalidResponse }
        let anchor = currentClock()
        let spent = max(0, anchor.wall.timeIntervalSince(started.wall), anchor.uptime - started.uptime)
        let validated = anchor.wall.addingTimeInterval(-spent)
        let expiry = validated.addingTimeInterval(Self.maximumAge)
        let remaining = expiry.timeIntervalSince(anchor.wall)
        guard remaining > 0 else { throw HostedSessionError.invalidResponse }
        var lease = HostedWorkspaceLease(accountID: accountID, localToken: local.sessionToken,
            validatedAt: validated, expiresAt: expiry, lastSeen: anchor.wall)
        lease.clock = anchor
        lease.remaining = remaining
        try save(lease)
        // The new lease replaces any lease whose revocation was marked.
        unmarkAll()
        unrecordedRevocation = false
        latestObservation = lease
        return HostedWorkspaceAccess(lease: lease, offline: false)
    }
}
