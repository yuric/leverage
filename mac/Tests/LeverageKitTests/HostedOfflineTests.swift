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

    private func writeLease() throws {
        let lease = HostedWorkspaceLease(accountID: subject, localToken: token, validatedAt: start,
            expiresAt: start.addingTimeInterval(604_800), lastSeen: start)
        try localStore.save(String(decoding: JSONEncoder().encode(lease), as: UTF8.self))
        try accountStore.save("made-up-account-session")
    }

    private func access(_ host: String, now: Locked<Date>, elapsed: Locked<TimeInterval>,
                        response: StubURLProtocol.Answer = .failure(.notConnectedToInternet),
                        boot: UUID = UUID()) -> HostedAccountAccess {
        let session = StubURLProtocol.session(host: host, answer: response)
        return HostedAccountAccess(
            client: .init(session: session, accountEndpoint: URL(string: "https://\(host)/session")!),
            sessions: accountStore, leases: localStore, now: { now.value }, elapsed: { elapsed.value }, boot: boot)
    }

    private let url = URL(string: "http://127.0.0.1:47130")!

    @Test("offline reopen allows the last second, persists last-seen and locks exactly at seven days")
    func boundary() async throws {
        try writeLease()
        let wall = Locked(start.addingTimeInterval(604_799)), elapsed = Locked(0.0)
        let service = access("offline-boundary.test", now: wall, elapsed: elapsed)
        let restored = try #require(try await service.restore(at: url, revoking: { _ in }))
        #expect(restored.offline && restored.lease.accountID == subject)
        #expect(restored.lease.validatedAt == start)
        #expect(restored.lease.lastSeen == wall.value)
        elapsed.value = 1
        wall.value = start.addingTimeInterval(604_800)
        await #expect(throws: HostedSessionError.onlineRequired) { _ = try await service.restore(at: url, revoking: { _ in }) }
        try await service.finishRevocation { _ in }
        #expect(try localStore.load() == nil)
    }

    @Test("a backward step and a restart before persisted last-seen pause the lease")
    func rollback() async throws {
        try writeLease()
        let wall = Locked(start.addingTimeInterval(600)), elapsed = Locked(0.0)
        let service = access("offline-rollback.test", now: wall, elapsed: elapsed)
        _ = try await service.restore(at: url, revoking: { _ in })
        elapsed.value = 600
        wall.value = start.addingTimeInterval(601)
        await #expect(throws: HostedSessionError.clockPaused) { _ = try await service.restore(at: url, revoking: { _ in }) }

        try writeLease()
        let reboot = access("offline-restart.test", now: wall, elapsed: elapsed)
        _ = try await reboot.restore(at: url, revoking: { _ in })
        wall.value = start.addingTimeInterval(500)
        let next = access("offline-restart-next.test", now: wall, elapsed: elapsed)
        await #expect(throws: HostedSessionError.clockPaused) { _ = try await next.restore(at: url, revoking: { _ in }) }
        wall.value = start.addingTimeInterval(602)
        let recovered = try #require(try await next.restore(at: url, revoking: { _ in }))
        #expect(recovered.offline)
        #expect(recovered.lease.expiresAt == start.addingTimeInterval(604_800))
    }

    @Test("a native account rejection discards the lease and the hosted credential")
    func rejection() async throws {
        try writeLease()
        let service = access("offline-rejection.test", now: Locked(start), elapsed: Locked(0),
            response: .init(status: 401, json: #"{"error":"Sign in to Leverage again."}"#))
        await #expect(throws: HostedSessionError.rejected) { _ = try await service.restore(at: url, revoking: { _ in }) }
        try await service.finishRevocation { _ in }
        #expect(try localStore.load() == nil)
        #expect(try accountStore.load() == nil)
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
        let service = access("offline-\(UUID()).test", now: Locked(start), elapsed: Locked(0), response: response)
        let result = try #require(try await service.restore(at: url, revoking: { _ in Issue.record("revoked lease") }))
        #expect(result.offline)
        #expect(result.lease.localToken == token)
        #expect(result.lease.expiresAt == start.addingTimeInterval(604_800))
        #expect(try accountStore.load() != nil)
    }

    @Test("a wall-clock step pauses access and correction reopens the original lease", arguments: [-3600.0, 864_000.0])
    func wallClockCorrection(step: TimeInterval) async throws {
        try writeLease()
        let wall = Locked(start), elapsed = Locked(0.0)
        let service = access("offline-\(UUID()).test", now: wall, elapsed: elapsed)
        let original = try #require(try await service.restore(at: url, revoking: { _ in }))
        wall.value = start.addingTimeInterval(60 + step)
        elapsed.value = 60
        #expect(throws: HostedSessionError.clockPaused) { _ = try service.checkpoint(original.lease) }
        try await service.finishRevocation { _ in Issue.record("a clock anomaly revoked the stored lease") }
        wall.value = start.addingTimeInterval(120)
        elapsed.value = 120
        let restored = try #require(try await service.restore(at: url, revoking: { _ in }))
        #expect(restored.offline)
        #expect(restored.lease.localToken == token)
        #expect(restored.lease.expiresAt == original.lease.expiresAt)
        let (_, remaining) = try service.checkpoint(restored.lease)
        #expect(remaining == 604_680)
    }

    @Test("relaunch on the same boot counts sleep and cannot move the deadline", arguments: [-3600.0, 864_000.0])
    func wallStepAcrossRelaunch(step: TimeInterval) async throws {
        try writeLease()
        let epoch = UUID()
        let wall = Locked(start), elapsed = Locked(120.0)
        let service = access("offline-\(UUID()).test", now: wall, elapsed: elapsed, boot: epoch)
        _ = try await service.restore(at: url, revoking: { _ in })
        wall.value = start.addingTimeInterval(300 + step)
        elapsed.value = 420
        let next = access("offline-\(UUID()).test", now: wall, elapsed: elapsed, boot: epoch)
        await #expect(throws: HostedSessionError.clockPaused) {
            _ = try await next.restore(at: url, revoking: { _ in Issue.record("revoked the paused lease") })
        }
        wall.value = start.addingTimeInterval(300)
        let revived = try #require(try await next.restore(at: url, revoking: { _ in }))
        #expect(revived.lease.expiresAt == start.addingTimeInterval(604_800))
        let (_, remaining) = try next.checkpoint(revived.lease)
        #expect(remaining == 604_500)
    }
}
