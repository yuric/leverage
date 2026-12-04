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
///
/// The lease also names, by its SHA-256, the hosted session it was last
/// validated with for `accountID` (`hostedSession`), so that a hosted
/// session of another account is told from this Mac's data alone, with no
/// network. A lease an earlier build stored has none: it is decided once
/// (`HostedAccountAccess.decided`), bound to the hosted session stored
/// beside it or marked `onlineRequired`, which only an online validation
/// replaces.
public struct HostedWorkspaceLease: Codable, Sendable, HidesToken {
    public let accountID: UUID
    public let localToken: String
    public let validatedAt: Date
    public let expiresAt: Date
    public fileprivate(set) var lastSeen: Date
    /// Builds before the revocation record looked for this mark alone; it is
    /// still written for them, and still read, but a sign-out is recorded
    /// by `RevocationRecord`.
    public fileprivate(set) var pendingRevocation: Bool? = nil
    public fileprivate(set) var hostedSession: String? = nil
    fileprivate var clock: HostedLeaseClock? = nil
    fileprivate var remaining: TimeInterval? = nil
    public var fieldsWithoutToken: [(String, String)] { [] }

    public var offlineDeadline: Date {
        guard let clock, let remaining else { return expiresAt }
        return min(expiresAt, clock.wall.addingTimeInterval(remaining))
    }

    init(accountID: UUID, localToken: String, validatedAt: Date, expiresAt: Date, lastSeen: Date,
         pendingRevocation: Bool? = nil, hostedSession: String? = nil) {
        self.accountID = accountID
        self.localToken = localToken
        self.validatedAt = validatedAt
        self.expiresAt = expiresAt
        self.lastSeen = lastSeen
        self.pendingRevocation = pendingRevocation
        self.hostedSession = hostedSession.map(Self.digest)
    }

    /// How a lease names a hosted session: its SHA-256, never the bearer.
    static func digest(_ bearer: String) -> String { SHA256Hasher.hex(Data(bearer.utf8)) }

    /// What an earlier build's lease names once this build declined to bind
    /// it offline: no hosted session's SHA-256, so none matches it.
    static let onlineRequired = "online-required"
}

public struct HostedWorkspaceAccess: Sendable {
    public let lease: HostedWorkspaceLease
    public let offline: Bool
}

/// The hosted account's access to this Mac's workspace: sign-in, the
/// seven-day offline lease (FR-053), and its revocation.
///
/// Two invariants hold here, each in one place:
///
/// - A stored lease is used without a new grant (offline, or by renewing
///   it) only through `usableLease`, which needs the lease to be bound to
///   the hosted session stored now (`HostedWorkspaceLease.hostedSession`)
///   and `revocation(for:)` to answer `absent`.
/// - A revocation is recorded exactly when `RevocationRecord` wrote it, and
///   `revocation(for:)` is the one reading of it: absent, present or
///   unreadable. Anything but absent opens nothing. Only a record that was
///   read names a lease to revoke: one that cannot be read blocks, and
///   revokes nothing.
/// - Whatever begins a revocation writes the record first, from what this
///   process already holds in memory, before it asks the Keychain anything
///   (`beginRevocation`, `observe`, `signOut`): a process that ends while
///   the Keychain is still answering leaves the revocation recorded.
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
    /// Local tokens to revoke that this process knows of, also ones no
    /// longer stored, until the device API acknowledges each.
    private var pendingTokens: Set<String> = []
    private var latestObservation: HostedWorkspaceLease?
    private let record: RevocationRecord
    /// A revocation began that the record could not write: `revocation`
    /// answers present for the rest of this process, until a new sign-in.
    private var unrecordedRevocation = false
    /// The SHA-256 of the hosted session this process opened the workspace
    /// with, so that a sign-out can record it before it reads the Keychain.
    private var sessionInUse: String?
    /// The hosted session a sign-out in this process read, until the
    /// account service has been asked to revoke it (`finishHostedSignOut`).
    private var signedOutBearer: String?
    /// A hosted session signed out here is still in the Keychain, and the
    /// account service has not acknowledged its revocation: this build
    /// never uses it again, but a build before the record would. The Sign
    /// in screen says so while it is true.
    public private(set) var hostedSignOutUnsettled = false
    /// How much earlier than the hosted session's Keychain date an earlier
    /// build's lease may last have been seen and still be bound to it: the
    /// Keychain's date is whole seconds on some systems.
    private static let bindingSlack: TimeInterval = 5

    /// `revocationMarkers` is the record's folder, `revoked-leases/` in the
    /// support folder; nil keeps the record in memory.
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
        self.record = RevocationRecord(folder: revocationMarkers)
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

    // MARK: the record of revocations

    /// Whether a revocation is pending that keeps `bearer`'s workspace from
    /// being reopened or renewed: any lease's file, or a sign-out of that
    /// hosted session. A record that cannot be read answers `unreadable`,
    /// which every caller takes as present, and so does a revocation this
    /// process could not write.
    public func revocation(for bearer: String?) -> RevocationState {
        if unrecordedRevocation { return .present }
        guard let names = record.names() else { return .unreadable }
        let signedOut = names.contains(RevocationRecord.unknownSessionName)
            || bearer.map { names.contains(RevocationRecord.sessionName($0)) } == true
        let leaseFiles = names.contains { !$0.hasPrefix(RevocationRecord.sessionPrefix) }
        return signedOut || leaseFiles ? .present : .absent
    }

    /// The stored lease, when it may be used without a new grant: it is the
    /// one `previous` was, it is not being revoked, no revocation is pending
    /// for the hosted session stored now, and it was validated with that
    /// hosted session. Otherwise `onlineRequired`.
    ///
    /// A lease an earlier build stored names no hosted session, and is
    /// decided here first (`decided`).
    private func usableLease(_ previous: HostedWorkspaceLease) throws -> HostedWorkspaceLease {
        guard !unrecordedRevocation, let bearer = try sessions.load(), revocation(for: bearer) == .absent,
              var lease = try loadLease(), lease.pendingRevocation != true,
              !pendingTokens.contains(lease.localToken),
              lease.accountID == previous.accountID, lease.localToken == previous.localToken else {
            throw HostedSessionError.onlineRequired
        }
        if lease.hostedSession == nil { lease = try decided(lease, with: bearer) }
        let digest = HostedWorkspaceLease.digest(bearer)
        guard lease.hostedSession == digest else { throw HostedSessionError.onlineRequired }
        sessionInUse = digest
        return lease
    }

    /// Decides, once, a lease an earlier build stored, which names no hosted
    /// session: bound to `bearer`, the hosted session stored beside it, or
    /// marked `onlineRequired`, which only an online validation replaces
    /// (`bind`). The caller has read the record and found no revocation,
    /// and the lease is unmarked.
    ///
    /// Nothing an earlier build stored links the two: the bearer is opaque
    /// and the lease names only its account. What can be told offline is
    /// the order they were written in. Every earlier build revoked and
    /// cleared the stored lease before a sign-in stored a hosted session,
    /// and wrote the lease after it, at that sign-in and at every
    /// checkpoint since. So the lease is bound only when the Keychain says
    /// the hosted session was written no later than the lease was last
    /// seen (`SessionWriteDating`). A store that cannot say, and a hosted
    /// session written after the lease was last seen, as when the two were
    /// brought together from elsewhere, leave it for an online validation.
    ///
    /// The decision is written into the lease before anything else of this
    /// build is, since this build's own checkpoints move `lastSeen`.
    private func decided(_ stored: HostedWorkspaceLease, with bearer: String) throws -> HostedWorkspaceLease {
        var lease = stored
        let written = try? (sessions as? any SessionWriteDating)?.writtenAt()
        if let written, lease.lastSeen >= written.addingTimeInterval(-Self.bindingSlack) {
            lease.hostedSession = HostedWorkspaceLease.digest(bearer)
        } else {
            lease.hostedSession = HostedWorkspaceLease.onlineRequired
        }
        try save(lease)
        if latestObservation?.localToken == lease.localToken { latestObservation?.hostedSession = lease.hostedSession }
        return lease
    }

    /// Account for elapsed time while the app is open, including while idle.
    /// Flush the latest sample before a clean quit. A lease that runs out
    /// here is recorded as revoked before the Keychain is asked anything
    /// more (`observe`).
    public func checkpoint(
        _ previous: HostedWorkspaceLease, flush: Bool = false
    ) throws -> (HostedWorkspaceLease, TimeInterval) {
        let (observed, remaining) = try observe(try usableLease(previous), flush: flush)
        guard remaining > 0 else { throw HostedSessionError.onlineRequired }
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
        latestObservation = observed
        if remaining == 0 {
            // The expiry is recorded as soon as it is seen, under the name
            // of the lease just read, before the Keychain is read or
            // written again: either may fail, or never answer before the
            // process ends, and a restart with the clock corrected must not
            // find the earlier allowance.
            _ = record.write(RevocationRecord.leaseName(stored.localToken))
            observed.pendingRevocation = true
            latestObservation = observed
            beginRevocation()
        }
        if flush || stored.remaining == nil || stored.clock?.boot != current.boot ||
            (stored.remaining ?? 0) - remaining >= Self.checkpointInterval ||
            (remaining == 0 && stored.remaining != 0) {
            try save(observed)
        }
        return (observed, remaining)
    }

    /// Binds the stored lease of `accountID` to `bearer`, which the account
    /// service has just said is that account's.
    private func bind(_ bearer: String, accountID: UUID) {
        guard var lease = try? loadLease(), lease.accountID == accountID else { return }
        if let seen = latestObservation, seen.localToken == lease.localToken, seen.validatedAt == lease.validatedAt {
            lease = seen
        }
        let digest = HostedWorkspaceLease.digest(bearer)
        guard lease.hostedSession != digest else { return }
        lease.hostedSession = digest
        if (try? save(lease)) != nil, latestObservation?.localToken == lease.localToken { latestObservation = lease }
    }

    private func check(_ expected: UUID) throws {
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
    }

    /// Begins revoking the lease in use and the stored one. The record is
    /// written first, before the Keychain is asked anything: the file of
    /// the lease in use, which memory names, or `pending`, which names
    /// whatever lease is stored. Only then is the stored lease read, given
    /// its own file when it is another one, and marked in the Keychain for
    /// earlier builds. A failed call is retried on the next launch or
    /// sign-in, including after the native bearer ended.
    ///
    /// Answers whether the revocation is recorded, which is exactly whether
    /// the record wrote one of its files. When it did not, this process
    /// takes a revocation as pending until a new sign-in, and the caller is
    /// told so.
    @discardableResult
    public func beginRevocation() -> Bool {
        generation = UUID()
        var tokens: [String] = []
        var written = false
        // `pending` this call wrote, taken back below when nothing is stored.
        var wrotePending = false
        if let active = latestObservation?.localToken {
            tokens.append(active)
            pendingTokens.insert(active)
            written = record.write(RevocationRecord.leaseName(active))
        } else {
            let held = record.names()?.contains(RevocationRecord.pendingName) ?? true
            written = record.write(RevocationRecord.pendingName)
            wrotePending = written && !held
        }
        var storedReadable = true
        do {
            if var lease = try loadLease() {
                if !tokens.contains(lease.localToken) {
                    tokens.append(lease.localToken)
                    pendingTokens.insert(lease.localToken)
                    written = record.write(RevocationRecord.leaseName(lease.localToken)) || written
                }
                if lease.pendingRevocation != true {
                    lease.pendingRevocation = true
                    try? save(lease)
                }
            }
        } catch {
            storedReadable = false
        }
        // With no lease, stored or in use, there is nothing to reopen.
        guard !tokens.isEmpty || !storedReadable else {
            if wrotePending { record.remove { $0 == RevocationRecord.pendingName } }
            return true
        }
        return recorded(written)
    }

    private func recorded(_ written: Bool) -> Bool {
        if !written { unrecordedRevocation = true }
        return written
    }

    /// What a sign-out made sure of on this Mac, each half on its own.
    public struct SignOutRecord: Equatable, Sendable {
        /// The lease's revocation is recorded (`beginRevocation`).
        public let lease: Bool
        /// The Keychain no longer holds the hosted session. Its file in the
        /// record keeps this build from using a hosted session the Keychain
        /// kept, but a build before the record reads the Keychain alone, so
        /// the file does not settle this half: only forgetting the hosted
        /// session does, or the account service's revocation of it
        /// (`finishHostedSignOut`).
        public let session: Bool
    }

    /// Sign out on this Mac (MA-6). The record is written first, before the
    /// Keychain is asked anything: that the hosted session in use is signed
    /// out here (`session-unknown` when this process opened nothing with
    /// one), and the lease's revocation as `beginRevocation` writes it.
    /// Then the hosted session is read, given its own file, and forgotten.
    /// Answers what was made sure of; while a half is not, and the record
    /// holds none of it, this process reopens nothing.
    @discardableResult
    public func signOut() -> SignOutRecord {
        var marked = record.write(sessionInUse.map(RevocationRecord.sessionName(digest:)) ?? RevocationRecord.unknownSessionName)
        let leaseRecorded = beginRevocation()
        if case .success(let token?) = Result(catching: { try sessions.load() }) {
            signedOutBearer = token
            if HostedWorkspaceLease.digest(token) != sessionInUse {
                marked = record.write(RevocationRecord.sessionName(token)) || marked
            }
        }
        sessionInUse = nil
        let forgotten = forgetHostedSession()
        hostedSignOutUnsettled = !forgotten
        _ = recorded(marked || forgotten)
        return SignOutRecord(lease: leaseRecorded, session: forgotten)
    }

    /// Clears the stored hosted session; answers whether none is stored.
    private func forgetHostedSession() -> Bool {
        do {
            try sessions.clear()
            return try sessions.load() == nil
        } catch {
            return (try? sessions.load()) == .some(nil)
        }
    }

    /// Finishes the hosted half of a sign-out: forgets the hosted session
    /// when the Keychain still holds it, and asks the account service to
    /// revoke it. Answers whether the half is settled: the Keychain holds no
    /// hosted session, or the account service revoked it or already refuses
    /// it. Until then a build before the record could open the workspace
    /// with it, so the caller keeps saying so (`hostedSignOutUnsettled`),
    /// and the next launch tries again (`restore`).
    @discardableResult
    public func finishHostedSignOut() async -> Bool {
        let stored = try? sessions.load()
        var forgotten = stored == .some(nil)
        var bearers: [String] = []
        if let signedOutBearer { bearers.append(signedOutBearer) }
        if let kept = stored ?? nil, signedOut(kept) {
            forgotten = forgetHostedSession()
            if !bearers.contains(kept) { bearers.append(kept) }
        }
        var revoked = !bearers.isEmpty
        for bearer in bearers {
            do {
                try await client.revoke(bearer)
            } catch HostedSessionError.rejected {
                // The account service refuses it already.
            } catch {
                revoked = false
            }
        }
        if revoked { signedOutBearer = nil }
        hostedSignOutUnsettled = !(forgotten || revoked)
        return !hostedSignOutUnsettled
    }

    /// Whether the record says the owner signed out of `bearer` here. Only
    /// a record that was read says so.
    private func signedOut(_ bearer: String) -> Bool {
        if bearer == signedOutBearer { return true }
        guard let names = record.names() else { return false }
        return names.contains(RevocationRecord.sessionName(bearer)) || names.contains(RevocationRecord.unknownSessionName)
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

    /// Revokes every queued token, and the stored lease when a revocation
    /// names it: its Keychain mark, its own file, its hosted session's file,
    /// `pending` or `session-unknown`. A record that cannot be read names
    /// nothing: it opens nothing (`revocation(for:)`), and the listing is
    /// read again by the next call, but no lease is revoked for it, so the
    /// offline time left is there once the record can be read. A token
    /// stays queued until the device API acknowledges it; a stored lease
    /// that cannot be read does not hold back the queued ones.
    ///
    /// Only what was acknowledged leaves the record: each acknowledged
    /// token's file, and `pending` when the stored lease was read and no
    /// revocation began while this ran. A revocation that began meanwhile,
    /// for a newer lease, keeps its file. A sign-out of a hosted session
    /// stays recorded until the next sign-in.
    public func finishRevocation(using revoke: Revoker) async throws {
        let started = generation
        let names = record.names()
        var readFailure: (any Error)?
        do {
            if let stored = try loadLease(), revocationNames(stored, in: names) {
                pendingTokens.insert(stored.localToken)
            }
        } catch {
            readFailure = error
        }
        var acknowledged: Set<String> = []
        defer {
            let pendingCovered = readFailure == nil && generation == started && pendingTokens.isEmpty
            record.remove { name in
                acknowledged.contains(name) || (name == RevocationRecord.pendingName && pendingCovered)
            }
        }
        for token in pendingTokens {
            try await revokeKnown(token, using: revoke)
            acknowledged.insert(RevocationRecord.leaseName(token))
        }
        if let readFailure { throw readFailure }
    }

    /// Whether a revocation names `stored`: one this process began, the
    /// Keychain's own mark, or a file of the record. `names` nil is a
    /// record that cannot be read, which names nothing.
    private func revocationNames(_ stored: HostedWorkspaceLease, in names: Set<String>?) -> Bool {
        if stored.pendingRevocation == true || unrecordedRevocation { return true }
        guard let names else { return false }
        var named: Set<String> = [
            RevocationRecord.pendingName, RevocationRecord.unknownSessionName,
            RevocationRecord.leaseName(stored.localToken),
        ]
        if let session = stored.hostedSession { named.insert(RevocationRecord.sessionName(digest: session)) }
        return !names.isDisjoint(with: named)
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
        pendingTokens.remove(token)
    }

    public func restore(
        at url: URL, localPassword: String? = nil, revoking: @escaping Revoker
    ) async throws -> HostedWorkspaceAccess? {
        var expired = try loadLease()?.remaining == 0
        // A revocation not yet acknowledged is finished first.
        try await finishRevocation(using: revoking)
        guard let token = try sessions.load() else {
            hostedSignOutUnsettled = false
            beginRevocation()
            try await finishRevocation(using: revoking)
            return nil
        }
        // A revocation still pending, or a record that cannot be read, opens
        // nothing: not offline, not by renewal, and not with a hosted session
        // the owner signed out of here, which is forgotten and revoked again
        // until one of the two holds.
        guard revocation(for: token) == .absent else {
            if signedOut(token) { await finishHostedSignOut() }
            return nil
        }
        hostedSignOutUnsettled = false
        var prior = try loadLease()
        // An earlier build's lease is decided before this build writes it.
        if let lease = prior, lease.hostedSession == nil, lease.pendingRevocation != true {
            prior = try decided(lease, with: token)
        }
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
            if prior != nil { bind(token, accountID: user.id) }
            var renewed: OwnerSession?
            if !expired, let lease = prior {
                // Renewal uses the stored lease as offline access does.
                _ = try usableLease(lease)
                do {
                    renewed = try await client.exchange(token, at: url, renewing: lease.localToken, localPassword: localPassword)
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
                return try accept(accountID: user.id, local: local, started: clock, hostedSession: token)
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
                // The owner signed in again: an earlier sign-out of a hosted
                // session here no longer stands in the way of this one.
                record.remove { $0.hasPrefix(RevocationRecord.sessionPrefix) }
                sessionInUse = HostedWorkspaceLease.digest(login.token)
                hostedSignOutUnsettled = false
                throw HostedSessionError.localPasswordRequired
            }
            do {
                try check(expected)
                try sessions.save(login.token)
                return try accept(accountID: login.user.id, local: local, started: clock, hostedSession: login.token)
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
        accountID: UUID, local: OwnerSession, started: HostedLeaseClock, hostedSession bearer: String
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
            validatedAt: validated, expiresAt: expiry, lastSeen: anchor.wall, hostedSession: bearer)
        lease.clock = anchor
        lease.remaining = remaining
        try save(lease)
        // The new lease, validated online, replaces whatever was revoked:
        // the record is emptied, except the files of tokens whose
        // revocation is still waiting for the device API. A file that
        // cannot be removed keeps a revocation pending, so the next launch
        // asks for a sign-in again.
        let waiting = Set(pendingTokens.map(RevocationRecord.leaseName))
        record.remove { !waiting.contains($0) }
        unrecordedRevocation = false
        sessionInUse = HostedWorkspaceLease.digest(bearer)
        hostedSignOutUnsettled = false
        latestObservation = lease
        return HostedWorkspaceAccess(lease: lease, offline: false)
    }
}
