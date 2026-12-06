import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LeverageTestSupport
import Testing

@testable import LeverageKit

/// The invariants that make a hosted sign-out hold and keep a workspace to
/// its own hosted account, driven through the orderings the reviews of
/// #275, #292 and #296 found. Each test names the finding it closes.
@MainActor
@Suite("Hosted session invariants", .serialized)
final class HostedSessionInvariantsTests {
    private let start = Date()
    /// A host of each test's own, and a workspace port no other suite
    /// scripts: the stub routes by host and port alone, since Linux's
    /// FoundationNetworking does not show a session's added headers (the
    /// stub's scope) to a URL protocol.
    private let host = "hosted-invariants-\(UUID().uuidString.lowercased()).test"
    private static let workspace = "127.0.0.1:47136"
    private let accountA = UUID(uuidString: "5B9144B7-3C5F-4425-90E9-11BF3C65521A")!
    private let accountB = UUID(uuidString: "0D6E2C1A-7F45-4B8E-9C21-3A5D8E0F1B72")!
    private let bearerA = "made-up-hosted-session-a"
    private let bearerB = "made-up-hosted-session-b"
    private let localToken = "made-up-local-session"
    private let accountStore = FakeSessionStore()
    private let localStore = FakeSessionStore()
    private let url = URL(string: "http://\(HostedSessionInvariantsTests.workspace)")!
    nonisolated private static let grant = "lwg_" + String(repeating: "g", count: 43)

    /// The account service: who each bearer is, or a failure for every call.
    private final class AccountService: @unchecked Sendable {
        let users = Locked<[String: UUID]>([:])
        let unreachable = Locked(false)
        let requests = Locked<[String]>([])
        /// The hosted sessions it was asked to revoke, and did.
        let revoked = Locked<[String]>([])
        /// When set, an account deletion is refused with 401 and a
        /// revocation is answered, each once this is signalled: a reply
        /// that arrives late.
        let hold = Locked<DispatchSemaphore?>(nil)
        /// When set, who a hosted session is answered once this is signalled.
        let holdValidation = Locked<DispatchSemaphore?>(nil)
        /// Whether a held account deletion is confirmed (204) and not refused.
        let deletes = Locked(false)

        func answer(_ request: URLRequest) -> StubURLProtocol.Answer {
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? ""
            requests.update { $0.append("\(method) \(path)") }
            if unreachable.value { return .failure(.timedOut) }
            let bearer = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
            switch (method, path) {
            case ("GET", "/session"):
                guard let bearer, let id = users.value[bearer] else {
                    return .init(status: 401, json: #"{"error":"Sign in to Leverage again."}"#)
                }
                let user = #"{"id":"\#(id.uuidString.lowercased())","email_address":"owner@example.invalid","email_verified":true}"#
                let known = StubURLProtocol.Answer(status: 200, json: #"{"user":\#(user)}"#)
                return holdValidation.value.map(known.held(until:)) ?? known
            case ("POST", "/workspace_grants"):
                return .init(status: 201, json: #"{"grant":"\#(HostedSessionInvariantsTests.grant)"}"#)
            case ("DELETE", "/session"), ("POST", "/account_deletion"):
                let refusal = StubURLProtocol.Answer(status: 401, json: #"{"error":"Sign in to Leverage again."}"#)
                if let hold = hold.value, method == "POST" {
                    return (deletes.value ? StubURLProtocol.Answer(status: 204, json: "") : refusal).held(until: hold)
                }
                guard let bearer, users.value[bearer] != nil else { return refusal }
                if method == "DELETE" { revoked.update { $0.append(bearer) } }
                let done = StubURLProtocol.Answer(status: 204, json: "")
                return hold.value.map(done.held(until:)) ?? done
            default:
                return .init(status: 404, json: "{}")
            }
        }
    }

    private let service = AccountService()
    /// The device API's exchanges, with the local token each asked to renew.
    private let exchanges = Locked<[String?]>([])

    private func access(markers: URL? = nil, wall: Locked<Date>? = nil) -> HostedAccountAccess {
        let service = service
        let session = StubURLProtocol.session(host: host) { request, _ in service.answer(request) }
        let exchanges = exchanges
        _ = StubURLProtocol.session(host: Self.workspace) { request, _ in
            exchanges.update { $0.append(request.value(forHTTPHeaderField: "X-Leverage-Owner-Session")) }
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            let outcome = CommandOutcome<OwnerSessionAnswer>.completed(
                .shown(OwnerSession(userID: UUID(), sessionToken: "made-up-renewed-session", createdAt: Date(),
                                    expiresAt: Date().addingTimeInterval(604_800))),
                key: key, command: .signIn)
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(outcome))
        }
        let now = start
        return HostedAccountAccess(
            client: HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!),
            sessions: accountStore, leases: localStore, now: { wall?.value ?? now }, elapsed: { 0 },
            revocationMarkers: markers)
    }

    private func storeLease(of account: UUID, boundTo bearer: String?, token: String? = nil) throws {
        let lease = HostedWorkspaceLease(accountID: account, localToken: token ?? localToken, validatedAt: start,
            expiresAt: start.addingTimeInterval(604_800), lastSeen: start, hostedSession: bearer)
        try localStore.save(String(decoding: JSONEncoder().encode(lease), as: UTF8.self))
    }

    private func storedLease() throws -> HostedWorkspaceLease? {
        try localStore.load().map { try JSONDecoder().decode(HostedWorkspaceLease.self, from: Data($0.utf8)) }
    }

    // MARK: one hosted account per lease item (ADR 0041)

    @Test("a grant over another account's stored lease is flagged and logged with no account, token or lease value; the same account's or none is not")
    func grantOverAnotherAccountsLeaseIsFlagged() {
        let lines = Locked<[String]>([])
        let log = Log(component: "hosted-access", write: { line in lines.update { $0.append(line) } })
        let stored = HostedWorkspaceLease(accountID: accountA, localToken: localToken, validatedAt: start,
            expiresAt: start.addingTimeInterval(604_800), lastSeen: start, hostedSession: bearerA)

        #expect(!HostedAccountAccess.flagsAnotherAccount(stored: nil, granting: accountB, log: log))
        #expect(!HostedAccountAccess.flagsAnotherAccount(stored: stored, granting: accountA, log: log))
        #expect(lines.value.isEmpty)

        #expect(HostedAccountAccess.flagsAnotherAccount(stored: stored, granting: accountB, log: log))
        #expect(lines.value.count == 1)
        let line = lines.value.joined()
        #expect(line.contains("hosted-access warning: a grant for another hosted account"))
        for secret in [accountA.uuidString, accountB.uuidString, accountA.uuidString.lowercased(),
                       accountB.uuidString.lowercased(), localToken, bearerA,
                       HostedWorkspaceLease.digest(bearerA)] {
            #expect(!line.contains(secret))
        }
    }

    // MARK: invariant A: identity bound at rest

    // Finding 1 on #296: account A's hosted session, account B's valid
    // lease, and the account service out of reach. Nothing on the network
    // says whose the session is, so the Mac's own data must.
    @Test("a hosted session of another account than the lease's is told from this Mac's data alone, with no network")
    func otherAccountsSessionWithNoNetwork() async throws {
        service.unreachable.value = true
        try storeLease(of: accountB, boundTo: bearerB)
        try accountStore.save(bearerA)
        let mac = access()
        await #expect(throws: HostedSessionError.onlineRequired) {
            _ = try await mac.restore(at: url, revoking: { _ in Issue.record("revoked B's lease") })
        }
        #expect(mac.offlineReleaseDeadline() == nil)
        #expect(try storedLease()?.accountID == accountB, "the lease is left to its own account")

        // With B's own session it reopens offline, from the same data.
        try accountStore.save(bearerB)
        let restored = try #require(try await access().restore(at: url, revoking: { _ in }))
        #expect(restored.offline && restored.lease.accountID == accountB)
    }

    /// A lease as v0.1.0-beta.6 wrote it to the Keychain: JSONEncoder's
    /// defaults (dates as seconds since 2001), its budget, and no
    /// `hostedSession`, which that build did not have.
    private func storeEarlierBuildLease(of account: UUID, spent: TimeInterval = 86_400, seenAgo: TimeInterval = 0) {
        let validated = start.addingTimeInterval(-spent).timeIntervalSinceReferenceDate
        let seen = start.addingTimeInterval(-seenAgo).timeIntervalSinceReferenceDate
        localStore.token.value = #"{"accountID":"\#(account.uuidString)","localToken":"\#(localToken)","#
            + #""validatedAt":\#(validated),"expiresAt":\#(validated + 604_800),"lastSeen":\#(seen),"#
            + #""clock":{"boot":"\#(UUID().uuidString)","wall":\#(seen),"uptime":0},"remaining":\#(604_800 - spent)}"#
    }

    // FR-053 across an upgrade, as decided on #301: nothing an earlier
    // build stored ties its lease to the hosted session beside it (the
    // session is a random string, the lease names only its account), so
    // the lease is not honoured offline, even beside the hosted session of
    // its own sign-in. One online check binds it.
    @Test("a lease an earlier build stored opens nothing offline, even beside its own hosted session, and one online check binds it")
    func earlierLeaseNeedsOneOnlineCheck() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        storeEarlierBuildLease(of: accountB)
        try accountStore.save(bearerB)
        service.unreachable.value = true
        var revoked: [String] = []
        let mac = access(markers: markers.url)
        await #expect(throws: HostedSessionError.onlineRequired) {
            _ = try await mac.restore(at: url, revoking: { revoked.append($0) })
        }
        #expect(mac.offlineReleaseDeadline() == nil)
        #expect(try storedLease()?.accountID == accountB && storedLease()?.hostedSession == nil, "kept, and not bound")
        #expect(revoked.isEmpty && exchanges.value.isEmpty)

        // Online once: the account service says whose the session is.
        service.unreachable.value = false
        service.users.value = [bearerB: accountB]
        let online = try #require(try await access(markers: markers.url).restore(at: url, revoking: { revoked.append($0) }))
        #expect(!online.offline && online.lease.accountID == accountB)
        #expect(exchanges.value == [localToken], "the earlier build's device session was renewed, not dropped")
        #expect(try storedLease()?.hostedSession == HostedWorkspaceLease.digest(bearerB))

        // Bound now: it reopens offline, and not for another account.
        service.unreachable.value = true
        let offline = try #require(try await access(markers: markers.url).restore(at: url, revoking: { _ in }))
        #expect(offline.offline && offline.lease.accountID == accountB)
        try accountStore.save(bearerA)
        await #expect(throws: HostedSessionError.onlineRequired) {
            _ = try await access(markers: markers.url).restore(at: url, revoking: { _ in })
        }
    }

    // Finding 1 of the second review of #301: an earlier build's bytes for
    // account B's lease beside account A's hosted session, and the account
    // service out of reach. Nothing stored links the two, so the lease is
    // never bound offline.
    @Test("an earlier build's lease beside another account's hosted session opens nothing offline, and online only for its own account")
    func earlierLeaseOfAnotherAccountIsNotBound() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        storeEarlierBuildLease(of: accountB, seenAgo: 3600)
        try accountStore.save(bearerA)
        service.unreachable.value = true
        var revoked: [String] = []
        let mac = access(markers: markers.url)
        await #expect(throws: HostedSessionError.onlineRequired) {
            _ = try await mac.restore(at: url, revoking: { revoked.append($0) })
        }
        #expect(mac.offlineReleaseDeadline() == nil)
        #expect(try storedLease()?.hostedSession == nil)
        #expect(try storedLease()?.accountID == accountB, "the lease is left to its own account")

        // The next launch finds the lease this build wrote: still not bound.
        await #expect(throws: HostedSessionError.onlineRequired) {
            _ = try await access(markers: markers.url).restore(at: url, revoking: { revoked.append($0) })
        }
        #expect(try storedLease()?.hostedSession == nil)
        #expect(revoked.isEmpty && exchanges.value.isEmpty)

        // Online, the account service says whose the session is: another
        // account's opens nothing, and the lease's own account binds it.
        service.unreachable.value = false
        service.users.value = [bearerA: accountA, bearerB: accountB]
        await #expect(throws: HostedSessionError.wrongOwner) {
            _ = try await access(markers: markers.url).restore(at: url, revoking: { revoked.append($0) })
        }
        #expect(exchanges.value.isEmpty, "no device session was renewed for account A")
        try accountStore.save(bearerB)
        let owner = try #require(try await access(markers: markers.url).restore(at: url, revoking: { revoked.append($0) }))
        #expect(!owner.offline && owner.lease.accountID == accountB)
        #expect(exchanges.value == [localToken], "the lease's own account renewed it")
    }

    @Test("an earlier build's lease is not bound while the record holds a revocation or cannot be read", arguments: [false, true])
    func earlierLeaseNotBoundUnderARevocation(unreadable: Bool) async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        storeEarlierBuildLease(of: accountB)
        try accountStore.save(bearerB)
        service.unreachable.value = true
        try Data().write(to: markers.url.appendingPathComponent(RevocationRecord.sessionName(bearerA)))
        if unreadable { try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: markers.url.path) }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path) }
        if !unreadable { try Data().write(to: markers.url.appendingPathComponent(RevocationRecord.pendingName)) }
        _ = try? await access(markers: markers.url).restore(at: url, revoking: { _ in throw URLError(.cannotConnectToHost) })
        #expect(try storedLease()?.hostedSession == nil, "left unbound")
        #expect(exchanges.value.isEmpty)
    }

    // Finding 7 on #301.
    @Test("a file the record does not define, such as the Finder's, is no revocation: the lease reopens offline and nothing is revoked")
    func undefinedFileIsNotARevocation() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.unreachable.value = true
        try Data("finder".utf8).write(to: markers.url.appendingPathComponent(".DS_Store"))
        var revoked: [String] = []
        let mac = access(markers: markers.url)
        #expect(mac.revocation(for: bearerA) == .absent)
        let restored = try #require(try await mac.restore(at: url, revoking: { revoked.append($0) }))
        #expect(restored.offline)
        #expect(revoked.isEmpty, "the device session was not signed out")
        #expect(try FileManager.default.contentsOfDirectory(atPath: markers.url.path) == [".DS_Store"])
    }

    // MARK: invariant B: one record of revocations

    // Finding 2 on #296: a revocation recorded only in the support folder,
    // whose Keychain writes failed, then a restart with the record
    // unreadable while the hosted session is still valid. Finding 5 of the
    // second review of #301: unreadable opens nothing and revokes nothing;
    // the listing is read again, and only what it then names is revoked.
    @Test("a revocation the record holds but cannot be read at the next launch renews nothing and revokes nothing until the record is read")
    func unreadableRecordRenewsNothing() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA]
        let first = access(markers: markers.url)
        localStore.failure.value = CocoaError(.fileWriteUnknown)
        #expect(first.beginRevocation(), "nothing in use and the lease unreadable: one file, `pending`")
        localStore.failure.value = nil
        #expect(try FileManager.default.contentsOfDirectory(atPath: markers.url.path) == [RevocationRecord.pendingName])
        #expect(try storedLease()?.pendingRevocation != true, "the Keychain kept no mark")

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: markers.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path) }
        let second = access(markers: markers.url)
        #expect(second.revocation(for: bearerA) == .unreadable)
        var revoked: [String] = []
        let restored = try await second.restore(at: url, revoking: { revoked.append($0) })
        #expect(restored == nil)
        #expect(exchanges.value.isEmpty, "no device session was renewed, nor a new one issued")
        #expect(revoked.isEmpty, "a record that cannot be read names no lease to revoke")
        #expect(try storedLease() != nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path)
        var asked = false
        _ = try? await access(markers: markers.url).restore(at: url, revoking: {
            revoked.append($0)
            // The revocation the record names is acknowledged before anything is exchanged.
            asked = self.exchanges.value.isEmpty
        })
        #expect(revoked == [localToken] && asked, "read again, the record names the lease, and it is revoked first")
    }

    // Finding 1 of the fifth review of #301: the clean-up's own listing of
    // the record fails, and the folder can be read again before the
    // clean-up removes what it settled. `pending` was never read, so its
    // lease was never looked for: it stays.
    @Test("a clean-up whose listing of the record failed removes no `pending` it never read, also when the folder is readable again by its end")
    func pendingNeverReadIsKept() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA]
        let first = access(markers: markers.url)
        localStore.failure.value = CocoaError(.fileWriteUnknown)
        #expect(first.beginRevocation())
        localStore.failure.value = nil
        #expect(try FileManager.default.contentsOfDirectory(atPath: markers.url.path) == [RevocationRecord.pendingName])

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: markers.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path) }
        let second = access(markers: markers.url)
        // The lease is read between the two listings: the folder is
        // readable again from there.
        let folder = markers.url.path
        localStore.onAccess.value = { _ in
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        }
        var revoked: [String] = []
        try await second.finishRevocation { revoked.append($0) }
        localStore.onAccess.value = nil
        #expect(revoked.isEmpty, "the listing that failed named no lease")
        #expect(try FileManager.default.contentsOfDirectory(atPath: markers.url.path) == [RevocationRecord.pendingName])

        _ = try? await access(markers: markers.url).restore(at: url, revoking: { revoked.append($0) })
        #expect(revoked == [localToken], "read at the next launch, the record names the lease, and it is revoked")
    }

    // Finding 5 of the second review of #301: no revocation at all, the
    // record's folder unreadable for a while, the account service out of
    // reach and the device API answering.
    @Test("a record that cannot be listed blocks the workspace and revokes no lease: once it can be, the lease reopens offline with its remaining time")
    func unreadableRecordRevokesNoLease() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.unreachable.value = true
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: markers.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path) }
        var revoked: [String] = []
        let blocked = access(markers: markers.url)
        #expect(try await blocked.restore(at: url, revoking: { revoked.append($0) }) == nil)
        #expect(blocked.offlineReleaseDeadline() == nil)
        try await blocked.finishRevocation { revoked.append($0) }
        #expect(revoked.isEmpty, "the device session was not signed out")
        #expect(try storedLease()?.pendingRevocation != true)
        #expect(try accountStore.load() == bearerA)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path)
        // The same process reads the listing again, and so does a new one.
        for mac in [blocked, access(markers: markers.url)] {
            let restored = try #require(try await mac.restore(at: url, revoking: { revoked.append($0) }))
            #expect(restored.offline && restored.lease.offlineDeadline == start.addingTimeInterval(604_800))
        }
        #expect(revoked.isEmpty && exchanges.value.isEmpty)
    }

    // Finding 6 on #296: the lease ran out in memory, its Keychain write
    // failed, the next Keychain read failed, and the record cannot be
    // written.
    @Test("an expiry known only in memory is never reported as a recorded revocation")
    func expiryInMemoryIsNotRecorded() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.unreachable.value = true
        let wall = Locked(start)
        let mac = HostedAccountAccess(
            client: HostedSessionClient(
                session: StubURLProtocol.session(host: host, answers: [.failure(.timedOut)]),
                accountEndpoint: URL(string: "https://\(host)/session")!),
            sessions: accountStore, leases: localStore, now: { wall.value }, elapsed: { 0 },
            revocationMarkers: markers.url)
        let restored = try #require(try await mac.restore(at: url, revoking: { _ in }))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: markers.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path) }
        wall.value = start.addingTimeInterval(604_800)
        // The expiry is observed in memory; its Keychain write fails.
        localStore.saveFailure.value = CocoaError(.fileWriteUnknown)
        #expect(throws: CocoaError.self) { _ = try mac.checkpoint(restored.lease) }
        // The next Keychain read fails, and the record cannot be written.
        localStore.failLoads.value = 1
        #expect(mac.beginRevocation() == false)
        localStore.saveFailure.value = nil
        #expect(mac.revocation(for: bearerA) == .present, "this process still takes it as pending")
        #expect(throws: HostedSessionError.onlineRequired) { _ = try mac.checkpoint(restored.lease) }
    }

    private func offlineAccess(wall: Locked<Date>, markers: URL) -> HostedAccountAccess {
        HostedAccountAccess(
            client: HostedSessionClient(
                session: StubURLProtocol.session(host: host, answers: [.failure(.timedOut)]),
                accountEndpoint: URL(string: "https://\(host)/session")!),
            sessions: accountStore, leases: localStore, now: { wall.value }, elapsed: { 0 },
            revocationMarkers: markers)
    }

    // Finding 3 on #301: the app's lease watcher calls `checkpoint`; a
    // forward clock step spends the allowance there, and the Keychain write
    // of the expiry fails. The owner corrects the clock and restarts.
    @Test("an expiry the lease watcher sees is recorded before its Keychain write, so a restart with the clock corrected reopens nothing")
    func expiryRecordedBeforeTheKeychain() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        let wall = Locked(start)
        let mac = offlineAccess(wall: wall, markers: markers.url)
        let restored = try #require(try await mac.restore(at: url, revoking: { _ in }))
        #expect(restored.offline)

        wall.value = start.addingTimeInterval(604_800)
        localStore.saveFailure.value = CocoaError(.fileWriteUnknown)
        #expect(throws: CocoaError.self) { _ = try mac.checkpoint(restored.lease) }
        localStore.saveFailure.value = nil
        #expect(try storedLease()?.pendingRevocation != true, "the Keychain kept no mark")

        wall.value = start.addingTimeInterval(60)
        var revoked: [String] = []
        let next = offlineAccess(wall: wall, markers: markers.url)
        let reopened = try? await next.restore(at: url, revoking: { revoked.append($0) })
        #expect(reopened == nil, "the corrected clock does not give the allowance back")
        #expect(revoked == [localToken], "the expired lease is revoked")
    }

    // Finding 5 on #301: a cleanup waits on the device API; meanwhile
    // another cleanup finishes, a new lease is granted, and that lease's
    // revocation begins with only the record able to hold it.
    @Test("a cleanup that ends after a newer lease's revocation began removes only the files it acknowledged")
    func olderCleanupKeepsNewerRevocation() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA]
        let mac = access(markers: markers.url)
        #expect(mac.beginRevocation())
        let (release, finish) = AsyncStream<Void>.makeStream()
        let waiting = Locked(false)
        let older = Task {
            try await mac.finishRevocation { _ in
                waiting.value = true
                for await _ in release {}
            }
        }
        while !waiting.value { await Task.yield() }

        let renewed = try #require(try await mac.restore(at: url, revoking: { _ in }))
        #expect(!renewed.offline && renewed.lease.localToken == "made-up-renewed-session")
        localStore.saveFailure.value = CocoaError(.fileWriteUnknown)
        #expect(mac.beginRevocation(), "recorded by the record alone")
        localStore.saveFailure.value = nil

        finish.finish()
        try await older.value
        #expect(try FileManager.default.contentsOfDirectory(atPath: markers.url.path)
                == [RevocationRecord.leaseName("made-up-renewed-session")])
        #expect(mac.revocation(for: bearerA) == .present)
    }

    @Test("a hosted session the owner signed out of here is never used again, even when the Keychain kept it")
    func signedOutSessionIsNotReused() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA]
        let first = access(markers: markers.url)
        accountStore.failure.value = CocoaError(.fileWriteUnknown)
        #expect(first.signOut() == .init(lease: true, session: false),
                "the bearer could not be read: any hosted session is signed out in the record, and none is known forgotten")
        accountStore.failure.value = nil
        // The device API acknowledged the lease; the bearer survived.
        try await first.finishRevocation { _ in }
        #expect(try storedLease() == nil)
        #expect(try accountStore.load() == bearerA)

        let next = access(markers: markers.url)
        #expect(try await next.restore(at: url, revoking: { _ in }) == nil)
        #expect(exchanges.value.isEmpty, "the kept bearer opened nothing")
        #expect(try accountStore.load() == nil, "and is forgotten")
    }

    @Test("a sign-out is recorded exactly when the record is written; the Keychain's mark alone is not a record")
    func recordedOnlyByTheRecord() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        let mac = access(markers: markers.url)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: markers.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path) }
        #expect(mac.signOut() == .init(lease: false, session: true), "the Keychain forgot the hosted session")
        #expect(try storedLease()?.pendingRevocation == true, "still marked for builds before the record")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path)
        try accountStore.save(bearerA)
        #expect(access(markers: markers.url).signOut() == .init(lease: true, session: true))
    }

    // MARK: a process that ends at a Keychain call

    /// What a process that ended at one Keychain call left behind: the
    /// record's files and both Keychain items, before that call ran.
    private struct Moment: Sendable {
        let store: String
        let call: String
        let names: Set<String>
        let lease: String?
        let bearer: String?
    }

    /// Notes a `Moment` at every Keychain call from now on.
    private func watchKeychain(markers: URL) -> Locked<[Moment]> {
        let moments = Locked<[Moment]>([])
        let accountStore = accountStore, localStore = localStore
        for (name, store) in [("hosted session", accountStore), ("lease", localStore)] {
            store.onAccess.value = { call in
                let names = Set((try? FileManager.default.contentsOfDirectory(atPath: markers.path)) ?? [])
                moments.update {
                    $0.append(Moment(store: name, call: call, names: names, lease: localStore.token.value,
                                     bearer: accountStore.token.value))
                }
            }
        }
        return moments
    }

    private func stopWatching() {
        accountStore.onAccess.value = nil
        localStore.onAccess.value = nil
    }

    /// A new process over what `moment` left, the wall clock at `wall`.
    private func restart(from moment: Moment, wall: Date) throws -> (TemporaryFolder, HostedAccountAccess) {
        stopWatching()
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        for name in moment.names { try Data().write(to: markers.url.appendingPathComponent(name)) }
        localStore.token.value = moment.lease
        accountStore.token.value = moment.bearer
        return (markers, offlineAccess(wall: Locked(wall), markers: markers.url))
    }

    // Finding 3 of the second review of #301: the lease watcher's
    // `checkpoint` sees the allowance spent by a forward clock step, and the
    // process ends while a Keychain call after that is still waiting. The
    // owner corrects the clock and opens the app again.
    @Test("an expiry is recorded before the Keychain is asked anything more: a process that ends at any Keychain call after the expiry was seen reopens nothing")
    func expiryRecordedBeforeAnyKeychainCall() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        let wall = Locked(start)
        let mac = offlineAccess(wall: wall, markers: markers.url)
        let restored = try #require(try await mac.restore(at: url, revoking: { _ in }))

        wall.value = start.addingTimeInterval(604_800)
        let moments = watchKeychain(markers: markers.url)
        #expect(throws: HostedSessionError.onlineRequired) { _ = try mac.checkpoint(restored.lease) }
        stopWatching()
        // The expiry is seen from the lease's first read: every Keychain
        // call after it finds the lease's file already in the record.
        let read = try #require(moments.value.firstIndex { $0.store == "lease" && $0.call == "load" })
        let after = moments.value.dropFirst(read + 1)
        try #require(!after.isEmpty)
        for moment in after {
            #expect(moment.names == [RevocationRecord.leaseName(localToken)], "at the lease's \(moment.call)")
        }

        // Ended at the first of them: only the record holds the expiry.
        let ended = try #require(after.first)
        #expect(ended.lease.map { !$0.contains("pendingRevocation") } == true, "the Keychain kept no mark")
        var revoked: [String] = []
        let (folder, next) = try restart(from: ended, wall: start.addingTimeInterval(60))
        let reopened = try? await next.restore(at: url, revoking: { revoked.append($0) })
        #expect(reopened == nil, "the corrected clock does not give the allowance back")
        #expect(revoked == [localToken], "the expired lease is revoked")
        _ = folder

        // Ended before the lease was read, the process never saw the
        // expiry: the corrected clock finds the allowance the lease holds.
        let (earlier, before) = try restart(from: moments.value[read], wall: start.addingTimeInterval(60))
        var revokedThen: [String] = []
        let allowed = try #require(try await before.restore(at: url, revoking: { revokedThen.append($0) }))
        #expect(allowed.offline && revokedThen.isEmpty)
        _ = earlier
    }

    @Test("a sign-out is recorded before the Keychain is asked anything: a process that ends at any Keychain call of it opens nothing again",
          arguments: [true, false])
    func signOutRecordedBeforeAnyKeychainCall(opened: Bool) async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA]
        let mac = access(markers: markers.url)
        // Signed out from the workspace, or from the Sign in screen with
        // nothing opened by this process.
        if opened { _ = try #require(try await mac.restore(at: url, revoking: { _ in })) }
        exchanges.value = []

        let moments = watchKeychain(markers: markers.url)
        mac.signOut()
        stopWatching()
        try #require(!moments.value.isEmpty)
        for (index, moment) in moments.value.enumerated() {
            var revoked: [String] = []
            let folder = try TemporaryFolder(prefix: "leverage-revoked-leases")
            for name in moment.names { try Data().write(to: folder.url.appendingPathComponent(name)) }
            localStore.token.value = moment.lease
            accountStore.token.value = moment.bearer
            let next = access(markers: folder.url)
            let restored = try? await next.restore(at: url, revoking: { revoked.append($0) })
            #expect(restored == nil, "ended at Keychain call \(index), the \(moment.store)'s \(moment.call)")
            #expect(exchanges.value.isEmpty, "no device session issued or renewed after call \(index)")
            #expect(next.offlineReleaseDeadline() == nil)
        }
    }

    // Finding 2 of the fifth review of #301: the Keychain holds another
    // valid hosted session of the same account than the one the workspace
    // was opened with, and the process ends at a Keychain call of Sign out.
    @Test("a sign-out interrupted at any Keychain call opens nothing again, also with another hosted session of the account stored")
    func interruptedSignOutWithAnotherStoredSession() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA, bearerB: accountA]
        let mac = access(markers: markers.url)
        _ = try #require(try await mac.restore(at: url, revoking: { _ in }))
        accountStore.token.value = bearerB
        exchanges.value = []

        let moments = watchKeychain(markers: markers.url)
        mac.signOut()
        stopWatching()
        try #require(!moments.value.isEmpty)
        #expect(moments.value.first?.bearer == bearerB)
        for (index, moment) in moments.value.enumerated() {
            let folder = try TemporaryFolder(prefix: "leverage-revoked-leases")
            for name in moment.names { try Data().write(to: folder.url.appendingPathComponent(name)) }
            localStore.token.value = moment.lease
            accountStore.token.value = moment.bearer
            let next = access(markers: folder.url)
            let restored = try? await next.restore(at: url, revoking: { _ in })
            #expect(restored == nil, "ended at Keychain call \(index), the \(moment.store)'s \(moment.call)")
            #expect(exchanges.value.isEmpty, "no device session issued or renewed after call \(index)")
        }
        // Carried through, the mark for a hosted session not yet known is
        // gone: the one stored was named.
        let names = try FileManager.default.contentsOfDirectory(atPath: markers.url.path)
        #expect(!names.contains(RevocationRecord.unknownSessionName))
        #expect(names.contains(RevocationRecord.sessionName(bearerB)))
    }

    @Test("a revocation with no lease in use is recorded before the Keychain is read: a process that ends there revokes the stored lease at the next launch")
    func revocationRecordedBeforeAnyKeychainCall() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.unreachable.value = true
        let mac = access(markers: markers.url)
        let moments = watchKeychain(markers: markers.url)
        #expect(mac.beginRevocation())
        stopWatching()
        let first = try #require(moments.value.first)
        #expect(first.names == [RevocationRecord.pendingName])
        var revoked: [String] = []
        let (folder, next) = try restart(from: first, wall: start)
        let restored = try? await next.restore(at: url, revoking: { revoked.append($0) })
        #expect(restored == nil && revoked == [localToken])
        _ = folder
    }

    @Test("a revocation with nothing stored and nothing in use leaves the record empty")
    func revocationOfNothingLeavesNoFile() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        let mac = access(markers: markers.url)
        #expect(mac.beginRevocation())
        #expect(try FileManager.default.contentsOfDirectory(atPath: markers.url.path).isEmpty)
        #expect(mac.revocation(for: bearerA) == .absent)
    }

    // MARK: the hosted half of a sign-out

    // Finding 2 of the second review of #301: the Keychain keeps the hosted
    // session, the account service cannot be reached, and the device API
    // acknowledges the lease. The record keeps this build from using the
    // hosted session, but a build before the record reads the Keychain
    // alone, so the hosted half stays unsettled, at the next launch too.
    @Test("a hosted session the Keychain kept at Sign out stays unsettled, whatever the record holds, until it is forgotten or the account service revokes it")
    func survivingHostedSessionStaysUnsettled() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA]
        let first = access(markers: markers.url)
        _ = try #require(try await first.restore(at: url, revoking: { _ in }))
        service.unreachable.value = true
        accountStore.clearFailure.value = CocoaError(.fileWriteUnknown)
        #expect(first.signOut() == .init(lease: true, session: false))
        try await first.finishRevocation { _ in }
        #expect(await first.finishHostedSignOut() == false)
        #expect(first.hostedSignOutUnsettled)
        #expect(try FileManager.default.contentsOfDirectory(atPath: markers.url.path)
                == [RevocationRecord.sessionName(bearerA)], "this build's own record of it")
        #expect(try accountStore.load() == bearerA)

        // The next launch: still kept, still not revoked, still said.
        exchanges.value = []
        let second = access(markers: markers.url)
        #expect(try await second.restore(at: url, revoking: { _ in }) == nil)
        #expect(second.hostedSignOutUnsettled && exchanges.value.isEmpty)

        // The account service answers: revoked there, so no build can use it.
        service.unreachable.value = false
        service.requests.value = []
        let third = access(markers: markers.url)
        #expect(try await third.restore(at: url, revoking: { _ in }) == nil)
        #expect(!third.hostedSignOutUnsettled)
        #expect(service.requests.value == ["DELETE /session"])
        #expect(exchanges.value.isEmpty)
    }

    // Finding 2 of the third review of #301: the Keychain can neither
    // delete the hosted session nor be read, and the account service
    // cannot be reached. A read that failed says nothing of what is stored.
    @Test("a Keychain that cannot be read at Sign out settles nothing: only a read that finds no hosted session, or the account service, does")
    func unreadableKeychainSettlesNothing() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA]
        let first = access(markers: markers.url)
        _ = try #require(try await first.restore(at: url, revoking: { _ in }))
        service.unreachable.value = true
        accountStore.failure.value = CocoaError(.fileReadUnknown)
        #expect(first.signOut() == .init(lease: true, session: false))
        #expect(first.hostedSignOutUnsettled)
        try await first.finishRevocation { _ in }
        #expect(await first.finishHostedSignOut() == false)
        #expect(first.hostedSignOutUnsettled, "the hosted session is still in the Keychain")
        #expect(accountStore.token.value == bearerA)

        // The Keychain answers again at the next launch: the hosted
        // session is forgotten there, which settles it.
        accountStore.failure.value = nil
        exchanges.value = []
        let second = access(markers: markers.url)
        #expect(try await second.restore(at: url, revoking: { _ in }) == nil)
        #expect(!second.hostedSignOutUnsettled && accountStore.token.value == nil)
        #expect(exchanges.value.isEmpty)
    }

    // Finding 2 of the fourth review of #301: a hosted session read by an
    // earlier sign-out, which the account service never revoked, must not
    // settle a later sign-out of another hosted session.
    @Test("a hosted session an earlier sign-out read never settles a later sign-out that can neither read nor delete its own")
    func earlierSignOutSettlesNothingOfTheNext() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA, bearerB: accountA]
        let mac = access(markers: markers.url)
        _ = try #require(try await mac.restore(at: url, revoking: { _ in }))

        // The first sign-out, offline: the Keychain forgets the hosted
        // session, which settles it; the account service was not reached.
        service.unreachable.value = true
        #expect(mac.signOut() == .init(lease: true, session: true))
        try await mac.finishRevocation { _ in }
        #expect(await mac.finishHostedSignOut())

        // The owner is signed in again, with another hosted session.
        service.unreachable.value = false
        try storeLease(of: accountA, boundTo: bearerB)
        try accountStore.save(bearerB)
        _ = try #require(try await mac.restore(at: url, revoking: { _ in }))
        #expect(service.revoked.value.isEmpty)

        // The second sign-out can neither read nor delete it, and the
        // account service answers again.
        accountStore.failure.value = CocoaError(.fileReadUnknown)
        service.requests.value = []
        #expect(mac.signOut().session == false)
        try await mac.finishRevocation { _ in }
        #expect(await mac.finishHostedSignOut() == false, "revoking the earlier hosted session settles nothing of this one")
        #expect(mac.hostedSignOutUnsettled)
        #expect(accountStore.token.value == bearerB, "still in the Keychain")
        #expect(service.revoked.value == [bearerA], "the earlier one is still revoked, for its own sake")
    }

    private func arrived(_ request: String) async -> Bool {
        for _ in 0..<800 {
            if service.requests.value.contains(request) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    // Finding 5 of the fifth review of #301: the account service answers
    // an earlier sign-out's revocation after a later sign-out.
    @Test("an earlier sign-out's revocation answered late settles nothing of a later sign-out")
    func lateAcknowledgementOfAnEarlierSignOut() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA, bearerB: accountA]
        let mac = access(markers: markers.url)
        _ = try #require(try await mac.restore(at: url, revoking: { _ in }))

        // The first sign-out: the Keychain keeps the hosted session, and
        // the account service is slow to answer its revocation.
        accountStore.clearFailure.value = CocoaError(.fileWriteUnknown)
        #expect(mac.signOut().session == false)
        let hold = DispatchSemaphore(value: 0)
        service.hold.value = hold
        let first = Task { await mac.finishHostedSignOut() }
        try #require(await arrived("DELETE /session"))
        service.hold.value = nil
        accountStore.clearFailure.value = nil

        // Signed in again with another hosted session, and signed out of
        // it with a Keychain that can be neither read nor written.
        try await mac.finishRevocation { _ in }
        try storeLease(of: accountA, boundTo: bearerB)
        try accountStore.save(bearerB)
        _ = try #require(try await mac.restore(at: url, revoking: { _ in }))
        accountStore.failure.value = CocoaError(.fileReadUnknown)
        #expect(mac.signOut().session == false)
        #expect(mac.hostedSignOutUnsettled)

        hold.signal()
        #expect(await first.value, "the earlier one is revoked")
        #expect(mac.hostedSignOutUnsettled, "which settles nothing of the later one")
        #expect(await mac.finishHostedSignOut() == false)
    }

    // Finding 3 of the fifth review of #301: the deletion's request is the
    // open session's, and so is its reply.
    @Test("an account deletion whose request would start after the session's gate closed is not sent")
    func deletionNotStartedAfterTheGateClosed() async throws {
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA]
        let mac = access()
        let access = try #require(try await mac.restore(at: url, revoking: { _ in }))
        let gate = SessionGate()
        mac.opened(access.lease, gate: gate)
        // The session ends as the request is about to start.
        gate.beforeStart = { _ in gate.close() }
        service.requests.value = []
        await #expect(throws: CancellationError.self) { try await mac.deleteAccount(password: "made-up-password") }
        #expect(!service.requests.value.contains("POST /account_deletion"))
        #expect(accountStore.token.value == bearerA)
    }

    @Test("an account deletion refused after the owner signed in again ends nothing of the new session and clears none of its credentials")
    func deletionRefusedAfterANewSignIn() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA, bearerB: accountA]
        let mac = access(markers: markers.url)
        let opened = try #require(try await mac.restore(at: url, revoking: { _ in }))
        mac.opened(opened.lease, gate: SessionGate())
        let hold = DispatchSemaphore(value: 0)
        service.hold.value = hold
        let deletion = Task { try await mac.deleteAccount(password: "made-up-password") }
        try #require(await arrived("POST /account_deletion"))

        // Signed out, and in again with another hosted session, while the
        // account service has not answered the deletion.
        mac.signOut()
        try await mac.finishRevocation { _ in }
        try storeLease(of: accountA, boundTo: bearerB)
        try accountStore.save(bearerB)
        let again = try #require(try await mac.restore(at: url, revoking: { _ in }))
        let gate = SessionGate()
        let ended = Locked(false)
        mac.opened(again.lease, gate: gate, onEnding: { ended.value = true })
        let lease = localStore.token.value

        hold.signal()
        await #expect(throws: HostedSessionError.rejected) { try await deletion.value }
        #expect(gate.isOpen && !ended.value, "the new session is not ended")
        #expect(accountStore.token.value == bearerB)
        #expect(localStore.token.value == lease)
        #expect(try mac.openSession.load() == bearerB)
        #expect(mac.revocation(for: bearerB) == .absent)
    }

    // Finding 2 of the sixth review of #301: the opening the deletion was
    // asked in closes for a reason of its own, a Keychain that cannot be
    // read for a moment, and the account service then confirms the
    // deletion. The deleted account's lease opens nothing again.
    @Test("an account deletion confirmed after its opening closed still revokes that account's access: an offline restart opens nothing")
    func deletionConfirmedAfterItsOpeningClosed() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA]
        let mac = access(markers: markers.url)
        let opened = try #require(try await mac.restore(at: url, revoking: { _ in }))
        mac.opened(opened.lease, gate: SessionGate())
        let hold = DispatchSemaphore(value: 0)
        service.hold.value = hold
        service.deletes.value = true
        let deletion = Task { try await mac.deleteAccount(password: "made-up-password") }
        try #require(await arrived("POST /account_deletion"))

        // The app closes the session: nothing is revoked for that.
        accountStore.failure.value = CocoaError(.fileReadUnknown)
        mac.closed()
        #expect(try FileManager.default.contentsOfDirectory(atPath: markers.url.path).isEmpty)
        hold.signal()
        try await deletion.value
        accountStore.failure.value = nil
        service.hold.value = nil
        #expect(accountStore.token.value == bearerA, "the Keychain could not be asked")

        // A new process, offline.
        service.unreachable.value = true
        exchanges.value = []
        var revoked: [String] = []
        let next = access(markers: markers.url)
        let restored = try? await next.restore(at: url, revoking: { revoked.append($0) })
        #expect(restored == nil)
        #expect(revoked == [opened.lease.localToken], "the deleted account's device session is signed out")
        #expect(exchanges.value.isEmpty)
        #expect(next.offlineReleaseDeadline() == nil)
    }

    // Finding 1 of the seventh review of #301: the opening the deletion
    // was asked in closes, and the owner signs in to the same account
    // again before the account service confirms the deletion. The
    // confirmation is of the account: the second lease, with its own
    // hosted session and device session, opens nothing either, whatever
    // the device API has acknowledged by then.
    @Test(
        "a confirmed account deletion revokes every lease, hosted session and device session of that account, also ones of a later sign-in",
        arguments: ["none", "first", "both"])
    func deletionConfirmedAfterASecondSignIn(acknowledged: String) async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        let secondBearer = "made-up-hosted-session-a-again"
        let secondToken = "made-up-second-local-session"
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA, secondBearer: accountA]
        let mac = access(markers: markers.url)
        let opened = try #require(try await mac.restore(at: url, revoking: { _ in }))
        mac.opened(opened.lease, gate: SessionGate())
        let hold = DispatchSemaphore(value: 0)
        service.hold.value = hold
        service.deletes.value = true
        let deletion = Task { try await mac.deleteAccount(password: "made-up-password") }
        try #require(await arrived("POST /account_deletion"))

        // The workspace locks, and the owner signs in to the account
        // again: another hosted session, another device session.
        mac.closed()
        try accountStore.save(secondBearer)
        try storeLease(of: accountA, boundTo: secondBearer, token: secondToken)
        let gate = SessionGate()
        let ended = Locked(false)
        mac.opened(try #require(try storedLease()), gate: gate, onEnding: { ended.value = true })
        #expect(try mac.openSession.load() == secondBearer)

        hold.signal()
        try await deletion.value
        service.hold.value = nil
        #expect(!gate.isOpen && ended.value, "the second opening is the deleted account's too")
        #expect(accountStore.token.value == nil, "its hosted session is forgotten")
        #expect(mac.revocation(for: secondBearer) == .present)
        #expect(throws: HostedSessionError.onlineRequired) { _ = try mac.checkpoint(try #require(try self.storedLease())) }

        // The device API acknowledges none, the first or both.
        var asked: Set<String> = []
        try? await mac.finishRevocation { token in
            asked.insert(token)
            if acknowledged == "none" || (acknowledged == "first" && token == secondToken) { throw URLError(.notConnectedToInternet) }
        }
        if acknowledged == "both" { #expect(asked == [opened.lease.localToken, secondToken]) }

        // A new process, offline, with the second sign-in's Keychain as
        // a Keychain that forgot nothing would hold it.
        if acknowledged != "both" { try accountStore.save(secondBearer) }
        service.unreachable.value = true
        exchanges.value = []
        var revoked: [String] = []
        let next = access(markers: markers.url)
        let restored = try? await next.restore(at: url, revoking: {
            revoked.append($0)
            throw URLError(.notConnectedToInternet)
        })
        #expect(restored == nil)
        #expect(exchanges.value.isEmpty)
        #expect(next.offlineReleaseDeadline() == nil)
        if acknowledged != "both" { #expect(revoked == [secondToken], "the second device session is still to be signed out") }

        // The deleted account's file stands in no other account's way.
        guard acknowledged == "both" else { return }
        try accountStore.save(bearerB)
        try storeLease(of: accountB, boundTo: bearerB)
        let other = try #require(try await access(markers: markers.url).restore(at: url, revoking: { _ in }))
        #expect(other.offline && other.lease.accountID == accountB)
    }

    // Finding 3 of the eighth review of #301: account B's lease and
    // hosted session are stored while account A's deletion is on its way.
    // The confirmation is of A: nothing of B is marked, queued or cleared.
    @Test("a confirmed deletion of one account leaves another account's stored lease as it was: only the deleted account's device sessions are signed out")
    func deletionLeavesAnotherAccountsLease() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA, bearerB: accountB]
        let mac = access(markers: markers.url)
        let opened = try #require(try await mac.restore(at: url, revoking: { _ in }))
        let gate = SessionGate()
        mac.opened(opened.lease, gate: gate)
        let hold = DispatchSemaphore(value: 0)
        service.hold.value = hold
        service.deletes.value = true
        let deletion = Task { try await mac.deleteAccount(password: "made-up-password") }
        try #require(await arrived("POST /account_deletion"))

        // B's lease and hosted session are restored into the Keychain.
        let otherToken = "made-up-local-session-of-b"
        try accountStore.save(bearerB)
        try storeLease(of: accountB, boundTo: bearerB, token: otherToken)
        let before = localStore.token.value

        hold.signal()
        try await deletion.value
        service.hold.value = nil
        #expect(!gate.isOpen, "A's opening ended")
        #expect(localStore.token.value == before, "B's lease is not marked")
        #expect(accountStore.token.value == bearerB)
        var revoked: [String] = []
        try await mac.finishRevocation { revoked.append($0) }
        #expect(revoked == [opened.lease.localToken], "only A's device session")
        #expect(localStore.token.value == before)
        #expect(mac.revocation(for: bearerB) == .absent)

        // A new process, offline: B's offline time is still there.
        service.unreachable.value = true
        let restored = try #require(try await access(markers: markers.url).restore(at: url, revoking: { _ in
            Issue.record("signed out a device session at restart")
        }))
        #expect(restored.offline && restored.lease.accountID == accountB && restored.lease.localToken == otherToken)
    }

    // The own pass of the fifth round: every reply against "a reply of an
    // earlier state changes nothing". A check of the hosted account finds
    // another account's session, but is answered after a revocation began
    // and a workspace was opened again.
    @Test("a check of the hosted account answered after a revocation began ends nothing of what is open by then")
    func lateValidationEndsNothing() async throws {
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerB)
        service.users.value = [bearerA: accountA, bearerB: accountB]
        let mac = access()
        let hold = DispatchSemaphore(value: 0)
        service.holdValidation.value = hold
        let check = Task { try await mac.restore(at: url, revoking: { _ in }) }
        try #require(await arrived("GET /session"))
        service.holdValidation.value = nil

        mac.beginRevocation()
        try storeLease(of: accountB, boundTo: bearerB)
        let gate = SessionGate()
        mac.opened(try #require(try storedLease()), gate: gate)
        hold.signal()
        await #expect(throws: CancellationError.self) { _ = try await check.value }
        #expect(gate.isOpen, "the answer was of the state before")
        #expect(accountStore.token.value == bearerB)
        #expect(try mac.openSession.load() == bearerB)
    }

    // MARK: the open workspace's hosted session, and the one entry of its end

    /// What happened, in order: `ending` when the hook of the open session
    /// ran, and each Keychain call of either store.
    private func recordingOrder(of mac: HostedAccountAccess) throws -> Locked<[String]> {
        let order = Locked<[String]>([])
        mac.opened(try #require(try storedLease()), onEnding: { order.update { $0.append("ending") } })
        accountStore.onAccess.value = { call in order.update { $0.append("session " + call) } }
        localStore.onAccess.value = { call in order.update { $0.append("lease " + call) } }
        return order
    }

    // Finding 3 of the fourth review of #301, as a class: whatever ends the
    // open session ends it before any Keychain call that follows.
    @Test("every way the open session ends runs the app's hook first, before the Keychain is asked anything more",
          arguments: ["revocation", "sign-out", "expiry", "deletion", "deletion refused", "another account's session", "closed by the app"])
    func endingComesFirst(way: String) async throws {
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA, bearerB: accountB]
        let wall = Locked(start)
        let mac = access(wall: wall)
        let access = try #require(try await mac.restore(at: url, revoking: { _ in }))
        let order = try recordingOrder(of: mac)
        #expect(try mac.openSession.load() == bearerA)
        order.value = []
        switch way {
        case "revocation": mac.beginRevocation()
        case "sign-out": mac.signOut()
        case "expiry":
            wall.value = start.addingTimeInterval(8 * 86_400)
            #expect(throws: HostedSessionError.onlineRequired) { _ = try mac.checkpoint(access.lease) }
        case "deletion": try await mac.deleteAccount(password: "made-up-password")
        case "deletion refused":
            service.users.value = [:]
            await #expect(throws: HostedSessionError.rejected) { try await mac.deleteAccount(password: "made-up-password") }
        case "another account's session":
            accountStore.onAccess.value = nil
            try accountStore.save(bearerB)
            accountStore.onAccess.value = { call in order.update { $0.append("session " + call) } }
            await #expect(throws: HostedSessionError.wrongOwner) { _ = try await mac.restore(at: url, revoking: { _ in }) }
        default: mac.closed()
        }
        let seen = order.value
        let ended = try #require(seen.firstIndex(of: "ending"), "the hook ran: \(seen)")
        #expect(!seen[..<ended].contains { $0.hasSuffix("save") || $0.hasSuffix("clear") }, "no Keychain write before it: \(seen)")
        if ["revocation", "sign-out", "closed by the app"].contains(way) { #expect(ended == 0, "nothing at all before it: \(seen)") }
        #expect(seen.filter { $0 == "ending" }.count == 1)
        #expect(!mac.openSession.isOpen)
        #expect(throws: OpenHostedSession.NotTheOpenSession.self) { _ = try mac.openSession.load() }
    }

    // Finding 4 of the fourth review of #301: account B's hosted session
    // is stored while account A's workspace is open.
    @Test("the open workspace's hosted session is handed out only while the stored one is the one its lease was validated with")
    func openSessionIsTheLeasesOwn() async throws {
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA, bearerB: accountB]
        let mac = access()
        #expect(throws: OpenHostedSession.NotTheOpenSession.self) { _ = try mac.openSession.load() }
        let access = try #require(try await mac.restore(at: url, revoking: { _ in }))
        #expect(throws: OpenHostedSession.NotTheOpenSession.self, "validated, but the app opened nothing yet") {
            _ = try mac.openSession.load()
        }
        mac.opened(access.lease, onEnding: {})
        #expect(try mac.openSession.load() == bearerA)
        try accountStore.save(bearerB)
        #expect(throws: OpenHostedSession.NotTheOpenSession.self) { _ = try mac.openSession.load() }
        try accountStore.save(bearerA)
        #expect(try mac.openSession.load() == bearerA)
        try accountStore.clear()
        #expect(try mac.openSession.load() == nil, "none stored is a sign-out, not a mismatch")
        #expect(throws: OpenHostedSession.NotTheOpenSession.self) { try mac.openSession.save(bearerB) }
        #expect(throws: OpenHostedSession.NotTheOpenSession.self) { try mac.openSession.clear() }
    }

    @Test("a hosted session the account service already refuses is settled, and one the Keychain forgets is too")
    func hostedSignOutSettles() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        let mac = access(markers: markers.url)
        accountStore.clearFailure.value = CocoaError(.fileWriteUnknown)
        // The account service knows no such session: its 401.
        #expect(mac.signOut() == .init(lease: true, session: false))
        #expect(await mac.finishHostedSignOut())

        accountStore.clearFailure.value = nil
        service.unreachable.value = true
        let next = access(markers: markers.url)
        #expect(try await next.restore(at: url, revoking: { _ in }) == nil)
        #expect(try accountStore.load() == nil && !next.hostedSignOutUnsettled)
    }
}
