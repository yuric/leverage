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
                        response: StubURLProtocol.Answer = .failure(.notConnectedToInternet)) -> HostedAccountAccess {
        let session = StubURLProtocol.session(host: host, answer: response)
        return HostedAccountAccess(
            client: .init(session: session, accountEndpoint: URL(string: "https://\(host)/session")!),
            sessions: accountStore, leases: localStore, now: { now.value }, elapsed: { elapsed.value })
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

    @Test("an elapsed-time rollback and a restart before the persisted last-seen require online validation")
    func rollback() async throws {
        try writeLease()
        let wall = Locked(start.addingTimeInterval(600)), elapsed = Locked(0.0)
        let service = access("offline-rollback.test", now: wall, elapsed: elapsed)
        _ = try await service.restore(at: url, revoking: { _ in })
        elapsed.value = 600
        wall.value = start.addingTimeInterval(601)
        await #expect(throws: HostedSessionError.onlineRequired) { _ = try await service.restore(at: url, revoking: { _ in }) }

        try writeLease()
        let reboot = access("offline-restart.test", now: wall, elapsed: elapsed)
        _ = try await reboot.restore(at: url, revoking: { _ in })
        wall.value = start.addingTimeInterval(500)
        let next = access("offline-restart-next.test", now: wall, elapsed: elapsed)
        await #expect(throws: HostedSessionError.onlineRequired) { _ = try await next.restore(at: url, revoking: { _ in }) }
    }

    @Test("remote rejection or malformed identity discards any offline lease")
    func rejection() async throws {
        for response in [StubURLProtocol.Answer(status: 401, json: "{}"), .init(status: 200, json: "{}")] {
            try writeLease()
            let service = access("offline-rejection.test", now: Locked(start), elapsed: Locked(0), response: response)
            await #expect(throws: (any Error).self) { _ = try await service.restore(at: url, revoking: { _ in }) }
            try await service.finishRevocation { _ in }
            #expect(try localStore.load() == nil)
        }
    }
}
