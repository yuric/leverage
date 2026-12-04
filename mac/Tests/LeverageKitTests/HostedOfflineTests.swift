import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit

@MainActor
@Suite("Seven-day offline workspace access")
struct HostedOfflineTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let subject = UUID()
    private let token = "made-up-local-session"
    private let accountStore = FakeSessionStore()
    private let localStore = FakeSessionStore()

    private func writeLease(lastSeen: Date? = nil) throws {
        let lease = HostedWorkspaceLease(accountID: subject, localToken: token, validatedAt: start,
            expiresAt: start.addingTimeInterval(604_800), lastSeen: lastSeen ?? start,
            hostedSession: "made-up-account-session")
        try localStore.save(String(decoding: JSONEncoder().encode(lease), as: UTF8.self))
        try accountStore.save("made-up-account-session")
    }

    private func access(_ host: String, now: Locked<Date>, elapsed: Locked<TimeInterval>,
                        responses: [StubURLProtocol.Answer] = [.failure(.notConnectedToInternet)],
                        boot: UUID = UUID(), markers: URL? = nil) -> HostedAccountAccess {
        let session = StubURLProtocol.session(host: host, answers: responses)
        return HostedAccountAccess(
            client: .init(session: session, accountEndpoint: URL(string: "https://\(host)/session")!),
            sessions: accountStore, leases: localStore, now: { now.value }, elapsed: { elapsed.value }, boot: boot,
            revocationMarkers: markers)
    }

    private let url = URL(string: "http://127.0.0.1:47130")!

    @Test("offline reopen allows the last second, persists last-seen and locks at or after seven days",
          arguments: [0.0, 1.0])
    func boundary(secondsAfterExpiry: TimeInterval) async throws {
        try writeLease()
        let wall = Locked(start.addingTimeInterval(604_799)), elapsed = Locked(0.0)
        let service = access("offline-\(UUID()).test", now: wall, elapsed: elapsed)
        let restored = try #require(try await service.restore(at: url, revoking: { _ in }))
        #expect(restored.offline && restored.lease.accountID == subject)
        #expect(restored.lease.validatedAt == start)
        #expect(restored.lease.lastSeen == wall.value)
        #expect(try service.checkpoint(restored.lease).1 == 1)
        elapsed.value = 1 + secondsAfterExpiry
        wall.value = start.addingTimeInterval(604_800 + secondsAfterExpiry)
        await #expect(throws: HostedSessionError.onlineRequired) { _ = try await service.restore(at: url, revoking: { _ in }) }
        try await service.finishRevocation { _ in }
        #expect(try localStore.load() == nil)
    }

    @Test("a sign-out whose Keychain writes fail survives a restart: a new instance never reopens that lease offline")
    func signOutSurvivesRestart() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try writeLease()
        let wall = Locked(start), elapsed = Locked(0.0)
        let first = access("offline-\(UUID()).test", now: wall, elapsed: elapsed, markers: markers.url)
        let restored = try #require(try await first.restore(at: url, revoking: { _ in }))
        #expect(restored.offline)

        // The Keychain fails once the sign-out starts: neither marking the
        // lease nor clearing the hosted session is written.
        localStore.failure.value = CocoaError(.fileWriteUnknown)
        accountStore.failure.value = CocoaError(.fileWriteUnknown)
        first.beginRevocation()
        try? accountStore.clear()
        // The app quits before the device API acknowledges it; the Keychain works again.
        localStore.failure.value = nil
        accountStore.failure.value = nil
        #expect(try localStore.load() != nil && accountStore.load() != nil)

        let names = try FileManager.default.contentsOfDirectory(atPath: markers.url.path)
        #expect(names.count == 1)
        #expect(!names.contains { $0.contains(token) }, "the marker holds no token")

        let second = access("offline-\(UUID()).test", now: wall, elapsed: elapsed, markers: markers.url)
        var asked: [String] = []
        await #expect(throws: (any Error).self) {
            _ = try await second.restore(at: url, revoking: {
                asked.append($0)
                throw URLError(.notConnectedToInternet)
            })
        }
        #expect(asked == [token], "the new instance revokes the marked lease")
        #expect(throws: HostedSessionError.onlineRequired) { _ = try second.checkpoint(restored.lease) }
        #expect(second.offlineReleaseDeadline() == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: markers.url.path).count == 1,
                "the marker stays until the device API acknowledges the sign-out")

        try await second.finishRevocation { asked.append($0) }
        #expect(try localStore.load() == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: markers.url.path).isEmpty)
    }

    @Test("a record of revocations that cannot be read is taken as a pending one: the lease is not reopened offline")
    func unreadableMarkerRefusesOffline() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try writeLease()
        let wall = Locked(start), elapsed = Locked(0.0)
        let service = access("offline-\(UUID()).test", now: wall, elapsed: elapsed, markers: markers.url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: markers.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path) }
        // The device API answers, and is asked nothing: the lease is kept, not reopened.
        var asked: [String] = []
        #expect(try await service.restore(at: url, revoking: { asked.append($0) }) == nil)
        #expect(asked.isEmpty)
        #expect(service.offlineReleaseDeadline() == nil)
        #expect(try localStore.load() != nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path)
        let next = access("offline-\(UUID()).test", now: wall, elapsed: elapsed, markers: markers.url)
        let restored = try #require(try await next.restore(at: url, revoking: { _ in }))
        #expect(restored.offline, "with the record readable and empty, the lease reopens offline")
    }

    @Test("a sign-out the record could not write is reported, and this process reopens nothing offline")
    func unrecordedSignOutIsReported() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        try writeLease()
        let wall = Locked(start), elapsed = Locked(0.0)
        let service = access("offline-\(UUID()).test", now: wall, elapsed: elapsed, markers: markers.url)
        let restored = try #require(try await service.restore(at: url, revoking: { _ in }))
        #expect(restored.offline)

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: markers.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path) }
        #expect(service.beginRevocation() == false, "the Keychain's mark alone is no record")
        #expect(try FileManager.default.contentsOfDirectory(atPath: markers.url.path).isEmpty)
        #expect(throws: HostedSessionError.onlineRequired) { _ = try service.checkpoint(restored.lease) }
        #expect(service.offlineReleaseDeadline() == nil)
        await #expect(throws: (any Error).self) {
            _ = try await service.restore(at: url, revoking: { _ in throw URLError(.notConnectedToInternet) })
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path)
        localStore.failure.value = CocoaError(.fileWriteUnknown)
        #expect(service.beginRevocation(), "the record's file, with the Keychain failing")
        localStore.failure.value = nil
    }

    @Test("ten stop and rollback cycles still spend each hour across new boots")
    func rollback() async throws {
        try writeLease()
        let wall = Locked(start), elapsed = Locked(0.0)
        for hour in 1...10 {
            elapsed.value = 0
            let service = access("offline-\(UUID()).test", now: wall, elapsed: elapsed)
            let restored = try #require(try await service.restore(at: url, revoking: { _ in }))
            elapsed.value = 3600
            wall.value = start.addingTimeInterval(3600)
            #expect(try service.checkpoint(restored.lease).1 == Double(604_800 - hour * 3600))
            wall.value = start
        }
    }

    @Test("an hour spent running with the wall clock a day behind still counts")
    func elapsedDuringRollback() async throws {
        try writeLease()
        let wall = Locked(start), elapsed = Locked(0.0)
        let service = access("offline-\(UUID()).test", now: wall, elapsed: elapsed)
        let restored = try #require(try await service.restore(at: url, revoking: { _ in }))
        wall.value = start.addingTimeInterval(-86_400)
        elapsed.value = 3600
        #expect(try service.checkpoint(restored.lease).1 == 601_200)
    }

    @Test("an old lease, which names no hosted session, waits for one online check and keeps its expiry", arguments: [false, true])
    func legacyLeaseWaitsForOnline(wallMovedBack: Bool) async throws {
        // The bytes a build before the budget wrote: no clock, no
        // remaining time, and no hosted session named (FR-053).
        let reference = start.timeIntervalSinceReferenceDate
        localStore.token.value = #"{"accountID":"\#(subject.uuidString)","localToken":"\#(token)","#
            + #""validatedAt":\#(reference),"expiresAt":\#(reference + 604_800),"lastSeen":\#(reference + 7200)}"#
        try accountStore.save("made-up-account-session")
        let wall = Locked(start.addingTimeInterval(wallMovedBack ? -3600 : 3600))
        let service = access("offline-\(UUID()).test", now: wall, elapsed: Locked(0))
        var revoked: [String] = []
        await #expect(throws: HostedSessionError.onlineRequired) {
            _ = try await service.restore(at: url, revoking: { revoked.append($0) })
        }
        #expect(revoked.isEmpty)
        let kept = try #require(localStore.token.value.flatMap {
            try? JSONDecoder().decode(HostedWorkspaceLease.self, from: Data($0.utf8))
        })
        #expect(kept.localToken == token && kept.expiresAt == start.addingTimeInterval(604_800))
    }

    @Test("a hosted rejection on the next online check ends offline access")
    func rejection() async throws {
        try writeLease()
        let wall = Locked(start), elapsed = Locked(0.0)
        let service = access("offline-rejection.test", now: wall, elapsed: elapsed, responses: [
            .failure(.notConnectedToInternet), .init(status: 401, json: #"{"error":"Sign in to Leverage again."}"#),
        ])
        let restored = try #require(try await service.restore(at: url, revoking: { _ in }))
        #expect(restored.offline)

        wall.value = start.addingTimeInterval(60)
        elapsed.value = 60
        #expect(try service.checkpoint(restored.lease).1 == 604_740)
        var revoked: [String] = []
        await #expect(throws: HostedSessionError.rejected) {
            _ = try await service.restore(at: url, revoking: { revoked.append($0) })
        }
        #expect(throws: HostedSessionError.onlineRequired) { _ = try service.checkpoint(restored.lease) }
        #expect(try accountStore.load() == nil)
        try await service.finishRevocation { revoked.append($0) }
        #expect(revoked == [token])
        #expect(try localStore.load() == nil)
    }

    @Test("an inconclusive response preserves the lease and its existing deadline", arguments: [
        StubURLProtocol.Answer(status: 401, json: "<html>proxy</html>"), .init(status: 401, json: "{}"),
        .init(status: 401, json: #"{"error":"Unauthorized"}"#),
        .init(status: 200, json: "{}"), .init(status: 429, json: "{}"), .init(status: 503, json: "{}"),
        .init(status: 302, json: "{}"), .failure(.secureConnectionFailed), .failure(.cannotFindHost),
        .failure(.timedOut),
    ])
    func inconclusiveResponse(response: StubURLProtocol.Answer) async throws {
        try writeLease()
        let service = access("offline-\(UUID()).test", now: Locked(start), elapsed: Locked(0), responses: [response])
        let result = try #require(try await service.restore(at: url, revoking: { _ in Issue.record("revoked lease") }))
        #expect(result.offline)
        #expect(result.lease.localToken == token)
        #expect(result.lease.expiresAt == start.addingTimeInterval(604_800))
        #expect(try accountStore.load() != nil)
    }

    @Test("one hour of rollback and correction costs at most one additional hour")
    func wallClockCorrection() async throws {
        try writeLease()
        let wall = Locked(start), elapsed = Locked(0.0)
        let service = access("offline-\(UUID()).test", now: wall, elapsed: elapsed)
        let original = try #require(try await service.restore(at: url, revoking: { _ in }))
        wall.value = start.addingTimeInterval(-3600)
        elapsed.value = 3600
        #expect(try service.checkpoint(original.lease).1 == 601_200)
        for correction in 1...4 {
            wall.value = start.addingTimeInterval(Double(-3600 + correction * 1800))
            elapsed.value += 900
            #expect(try service.checkpoint(original.lease).1 == Double(601_200 - correction * 1800))
        }
    }

    @Test("offline restart spends elapsed time across boot changes and wall-only sleep")
    func restartAndSleep() async throws {
        try writeLease()
        let wall = Locked(start.addingTimeInterval(60)), elapsed = Locked(120.0)
        let service = access("offline-\(UUID()).test", now: wall, elapsed: elapsed)
        let first = try #require(try await service.restore(at: url, revoking: { _ in }))
        #expect(try service.checkpoint(first.lease).1 == 604_740)
        let beforeReboot = localStore.token.value
        wall.value = start.addingTimeInterval(90)
        elapsed.value = 1
        let next = access("offline-\(UUID()).test", now: wall, elapsed: elapsed)
        let second = try #require(try await next.restore(at: url, revoking: { _ in }))
        #expect(try next.checkpoint(second.lease).1 == 604_710)
        #expect(localStore.token.value != beforeReboot)
        wall.value = start.addingTimeInterval(420)
        #expect(try next.checkpoint(second.lease).1 == 604_380)
        #expect(second.lease.expiresAt == first.lease.expiresAt)
    }

    @Test("exhaustion survives correction and restart", arguments: [false, true])
    func stickyExhaustion(forwardStep: Bool) async throws {
        try writeLease()
        let wall = Locked(start), elapsed = Locked(0.0)
        let service = access("offline-\(UUID()).test", now: wall, elapsed: elapsed)
        let original = try #require(try await service.restore(at: url, revoking: { _ in }))
        wall.value = start.addingTimeInterval(forwardStep ? 604_801 : -3600)
        elapsed.value = forwardStep ? 60 : 604_801
        #expect(throws: HostedSessionError.onlineRequired) { _ = try service.checkpoint(original.lease) }
        wall.value = start.addingTimeInterval(120)
        elapsed.value = 1
        let next = access("offline-\(UUID()).test", now: wall, elapsed: elapsed)
        await #expect(throws: HostedSessionError.onlineRequired) {
            _ = try await next.restore(at: url, revoking: { _ in })
        }
    }

    @Test("ordinary checkpoints persist at most once a minute")
    func checkpointFrequency() async throws {
        try writeLease()
        let wall = Locked(start), elapsed = Locked(0.0)
        let service = access("offline-\(UUID()).test", now: wall, elapsed: elapsed)
        let original = try #require(try await service.restore(at: url, revoking: { _ in }))
        let initial = localStore.token.value
        for second in 1...59 {
            wall.value = start.addingTimeInterval(Double(second))
            elapsed.value = Double(second)
            #expect(try service.checkpoint(original.lease).1 == Double(604_800 - second))
            #expect(localStore.token.value == initial)
        }
        wall.value = start.addingTimeInterval(60)
        elapsed.value = 60
        #expect(try service.checkpoint(original.lease).1 == 604_740)
        #expect(localStore.token.value != initial)
    }
}
