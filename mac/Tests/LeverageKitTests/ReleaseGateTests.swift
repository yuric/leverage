import Foundation
import Testing
import LeverageTestSupport
@testable import LeverageKit

@MainActor
struct ReleaseGateTests {
    static let id = "e00e0000-0000-4000-8000-000000000001"
    static let other = "e00e0000-0000-4000-8000-000000000002"

    let currentDownload = URL(string: "https://ageoflever.com/download/mac")!

    func manifest(_ revision: Int = 1, status: String = "candidate", minimum: Int = 1, latest: Bool = false) -> Data {
        Data("""
        {"format":1,"revision":\(revision),"minimum_safe_sequence":\(minimum),"latest_approved":\(latest ? "\"\(Self.other)\"" : "null"),
         "builds":[{"id":"\(Self.id)","version":"0.1.0","sequence":1,"status":"\(status)"}\(latest ? ",{\"id\":\"\(Self.other)\",\"version\":\"0.1.1\",\"sequence\":2,\"status\":\"approved\",\"tag\":\"v0.1.1-beta.1\"}" : "")]}
        """.utf8)
    }

    @Test func promotionMetadataKeepsTheListedBuildAvailable() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = Data("""
        {"format":1,"revision":3,"minimum_safe_sequence":1,"latest_approved":null,
         "pending_download":{"action":"promote","build_id":"\(Self.id)","target":"\(Self.id)"},
         "builds":[{"id":"\(Self.id)","version":"0.1.0","sequence":1,"status":"approved",
         "tag":"v0.1.0-beta.1","sha256":"\(String(repeating: "a", count: 64))"}]}
        """.utf8)
        let gate = ReleaseGate(buildID: Self.id, folder: dir, fetch: { data })
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
    }

    @Test func candidateWithdrawalAndReplay() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = Locked(manifest())
        let gate = ReleaseGate(buildID: Self.id, folder: dir, fetch: { body.value })
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        body.value = manifest(2, status: "withdrawn", latest: true)
        #expect(await gate.check(offlineDeadline: { nil }) == .updateRequired(replacement: currentDownload))
        body.value = manifest()
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .updateRequired(replacement: currentDownload))
        let offline = ReleaseGate(buildID: Self.id, folder: dir, fetch: { throw URLError(.notConnectedToInternet) })
        #expect(await offline.check(offlineDeadline: { .distantFuture }) == .updateRequired(replacement: currentDownload))
    }

    @Test func offlineBoundariesAndMalformedReply() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Locked(Date(timeIntervalSince1970: 1_800_000_000))
        let reply = Locked<Result<Data, Error>>(.failure(URLError(.notConnectedToInternet)))
        let gate = ReleaseGate(buildID: Self.id, folder: dir, now: { now.value }, fetch: { try reply.value.get() })
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .unavailable)
        reply.value = .success(manifest())
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        reply.value = .failure(URLError(.notConnectedToInternet))
        now.value.addTimeInterval(604799)
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .allowed)
        now.value.addTimeInterval(1)
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .unavailable)
        reply.value = .success(manifest(2, minimum: 2))
        #expect(await gate.check(offlineDeadline: { nil }) == .updateRequired(replacement: nil))
        reply.value = .success(Data("{}".utf8))
        #expect(await gate.check(offlineDeadline: { nil }) != .allowed)
    }
    @Test func onlyAnExplicitBuildAndVerifiedTagCanOpen() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = Locked<Result<Data, Error>>(.success(manifest()))
        let gate = ReleaseGate(buildID: Self.other, folder: dir, fetch: { try body.value.get() })
        #expect(await gate.check(offlineDeadline: { nil }) == .unavailable)
        body.value = .success(manifest(2, latest: true))
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        let invalid = String(decoding: manifest(3, latest: true), as: UTF8.self)
            .replacingOccurrences(of: "v0.1.1-beta.1", with: "../../unverified")
        body.value = .success(Data(invalid.utf8))
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .unavailable)
        body.value = .failure(URLError(.timedOut))
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .unavailable)
    }

    @Test func rollbackKeepsBothBuildsAndOffersTheCurrentDownload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let two = String(decoding: manifest(1, latest: true), as: UTF8.self)
            .replacingOccurrences(of: #""status":"candidate""#, with: #""status":"approved","tag":"v0.1.0""#)
        let body = Locked(Data(two.utf8))
        let gate = ReleaseGate(buildID: Self.other, folder: dir, fetch: { body.value })
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        let rollback = two.replacingOccurrences(of: #""revision":1"#, with: #""revision":2"#)
            .replacingOccurrences(of: #""latest_approved":"\#(Self.other)""#, with: #""latest_approved":"\#(Self.id)""#)
            .replacingOccurrences(of: #""status":"approved","tag":"v0.1.1-beta.1""#,
                                  with: #""status":"withdrawn","tag":"v0.1.1-beta.1""#)
        body.value = Data(rollback.utf8)
        #expect(await gate.check(offlineDeadline: { nil }) == .updateRequired(replacement: currentDownload))
    }

    @Test func releaseAndOwnerBudgetsRemainSeparateDuringOutage() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let wall = Date(timeIntervalSince1970: 1_800_000_000)
        let uptime = Locked<TimeInterval>(1)
        let reply = Locked<Result<Data, Error>>(.success(manifest()))
        let gate = ReleaseGate(buildID: Self.id, folder: dir, now: { wall }, elapsed: { uptime.value },
                               fetch: { try reply.value.get() })
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        reply.value = .failure(URLError(.timedOut))
        let ownerEnd = wall.addingTimeInterval(30)
        #expect(await gate.check(offlineDeadline: { ownerEnd }) == .allowed)
        #expect(gate.deadline == ownerEnd)
        uptime.value += 604800
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .unavailable)
    }

}
