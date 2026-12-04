import Foundation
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
    private let host = "hosted-invariants.test"
    private var scope = UUID()
    private let accountA = UUID(uuidString: "5B9144B7-3C5F-4425-90E9-11BF3C65521A")!
    private let accountB = UUID(uuidString: "0D6E2C1A-7F45-4B8E-9C21-3A5D8E0F1B72")!
    private let bearerA = "made-up-hosted-session-a"
    private let bearerB = "made-up-hosted-session-b"
    private let localToken = "made-up-local-session"
    private let accountStore = FakeSessionStore()
    private let localStore = FakeSessionStore()
    private let url = URL(string: "http://127.0.0.1:47130")!
    nonisolated private static let grant = "lwg_" + String(repeating: "g", count: 43)

    /// The account service: who each bearer is, or a failure for every call.
    private final class AccountService: @unchecked Sendable {
        let users = Locked<[String: UUID]>([:])
        let unreachable = Locked(false)
        let requests = Locked<[String]>([])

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
                return .init(status: 200, json: #"{"user":\#(user)}"#)
            case ("POST", "/workspace_grants"):
                return .init(status: 201, json: #"{"grant":"\#(HostedSessionInvariantsTests.grant)"}"#)
            case ("DELETE", "/session"):
                return .init(status: 204, json: "")
            default:
                return .init(status: 404, json: "{}")
            }
        }
    }

    private let service = AccountService()
    /// The device API's exchanges, with the local token each asked to renew.
    private let exchanges = Locked<[String?]>([])

    private func access(markers: URL? = nil) -> HostedAccountAccess {
        scope = UUID()
        let service = service
        let session = StubURLProtocol.session(host: host, scope: scope) { request, _ in service.answer(request) }
        let exchanges = exchanges
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { request, _ in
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
            sessions: accountStore, leases: localStore, now: { now }, elapsed: { 0 }, revocationMarkers: markers)
    }

    private func storeLease(of account: UUID, boundTo bearer: String?) throws {
        let lease = HostedWorkspaceLease(accountID: account, localToken: localToken, validatedAt: start,
            expiresAt: start.addingTimeInterval(604_800), lastSeen: start, hostedSession: bearer)
        try localStore.save(String(decoding: JSONEncoder().encode(lease), as: UTF8.self))
    }

    private func storedLease() throws -> HostedWorkspaceLease? {
        try localStore.load().map { try JSONDecoder().decode(HostedWorkspaceLease.self, from: Data($0.utf8)) }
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

    @Test("a lease an earlier build stored, with no hosted session named, reopens offline only after one online validation binds it")
    func earlierLeaseBindsOnce() async throws {
        try storeLease(of: accountB, boundTo: nil)
        try accountStore.save(bearerB)
        service.unreachable.value = true
        await #expect(throws: HostedSessionError.onlineRequired) {
            _ = try await access().restore(at: url, revoking: { _ in })
        }
        #expect(try storedLease()?.hostedSession == nil)

        // Online, the account service says the session is B's: the lease is
        // bound, and renewed.
        service.unreachable.value = false
        service.users.value = [bearerB: accountB]
        let online = try #require(try await access().restore(at: url, revoking: { _ in }))
        #expect(!online.offline)
        #expect(exchanges.value == [localToken], "the stored lease was renewed")
        #expect(try storedLease()?.hostedSession == HostedWorkspaceLease.digest(bearerB))

        service.unreachable.value = true
        let offline = try #require(try await access().restore(at: url, revoking: { _ in }))
        #expect(offline.offline && offline.lease.accountID == accountB)
    }

    // MARK: invariant B: one record of revocations

    // Finding 2 on #296: a sign-out recorded only in the support folder,
    // whose Keychain writes failed, then a restart with the record
    // unreadable while the hosted session is still valid.
    @Test("a sign-out the record holds but cannot be read at the next launch renews nothing and opens nothing")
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
        #expect(revoked == [localToken], "the lease the sign-out named is revoked")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: markers.url.path) == [RevocationRecord.pendingName],
                "the record could not be emptied while unreadable, and stays")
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

    @Test("a hosted session the owner signed out of here is never used again, even when the Keychain kept it")
    func signedOutSessionIsNotReused() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try storeLease(of: accountA, boundTo: bearerA)
        try accountStore.save(bearerA)
        service.users.value = [bearerA: accountA]
        let first = access(markers: markers.url)
        accountStore.failure.value = CocoaError(.fileWriteUnknown)
        #expect(first.signOut(), "the bearer could not be read, so any hosted session is signed out")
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
        #expect(mac.signOut() == false)
        #expect(try storedLease()?.pendingRevocation == true, "still marked for builds before the record")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path)
        try accountStore.save(bearerA)
        #expect(access(markers: markers.url).signOut() == true)
    }
}
