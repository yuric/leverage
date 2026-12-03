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

    @Test func sourceBuildOnlyOffersAnApprovedNewerBuild() throws {
        let original = String(decoding: manifest(latest: true), as: UTF8.self)
        let indexed = original.replacingOccurrences(of: #""sequence":2,"#, with: #""sequence":2,"source_revision":42,"#)
        func offer(_ body: String, version: String = "0.1.1", revision: Int? = 41) throws -> ReleaseUpdate? {
            try ReleaseGate.sourceUpdate(in: Data(body.utf8), version: version, revision: revision)
        }
        #expect(try offer(indexed)?.sourceRevision == 42)
        #expect(try offer(indexed, revision: 42) == nil)
        #expect(try offer(indexed, revision: 43) == nil)
        #expect(try offer(indexed, revision: nil) == nil)
        #expect(try offer(original, version: "0.1.0", revision: nil)?.buildID == Self.other)
        #expect(try offer(original) == nil)
        #expect(try offer(String(decoding: manifest(), as: UTF8.self)) == nil)
        #expect(try offer(indexed.replacingOccurrences(of: #""format":1,"#, with: #""format":1,"pending_download":{},"#)) == nil)
        let explicitNull = indexed.replacingOccurrences(of: #""format":1,"#, with: #""format":1,"pending_download":null,"#)
        #expect(try offer(explicitNull)?.sourceRevision == 42)
    }

    @Test func overlappingChecksCannotApplyAnOlderReplyAfterANewerOne() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let firstFetch = AsyncStream<Void>.makeStream()
        let secondCheck = AsyncStream<Void>.makeStream()
        let releaseFirstFetch = AsyncStream<Void>.makeStream()
        var calls = 0
        let gate = ReleaseGate(buildID: Self.id, folder: dir, fetch: {
            calls += 1
            if calls == 1 {
                firstFetch.continuation.finish()
                for await _ in releaseFirstFetch.stream {}
                return manifest(1, latest: true)
            }
            return manifest(2, status: "withdrawn", latest: true)
        })

        let first = Task { await gate.check { nil } }
        for await _ in firstFetch.stream {}
        let second = Task {
            secondCheck.continuation.finish()
            return await gate.check { nil }
        }
        for await _ in secondCheck.stream {}
        releaseFirstFetch.continuation.finish()
        #expect(await first.value == .allowed)
        #expect(await second.value == .allowed)
        #expect(calls == 1)
        #expect(gate.availableUpdate?.buildID == Self.other)
        #expect(await gate.check { nil } == .updateRequired(replacement: currentDownload))
        #expect(gate.availableUpdate == nil)
    }

    @Test func overlappingOfflineChecksKeepTheirOwnAuthorization() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let failedFetch = AsyncStream<Void>.makeStream()
        let secondCheck = AsyncStream<Void>.makeStream()
        let releaseFailure = AsyncStream<Void>.makeStream()
        var calls = 0
        let gate = ReleaseGate(buildID: Self.id, folder: dir, fetch: {
            calls += 1
            if calls == 1 { return manifest() }
            failedFetch.continuation.finish()
            for await _ in releaseFailure.stream {}
            throw URLError(.notConnectedToInternet)
        })
        #expect(await gate.check { nil } == .allowed)
        let allowed = Task { await gate.check { .distantFuture } }
        for await _ in failedFetch.stream {}
        let denied = Task {
            secondCheck.continuation.finish()
            return await gate.check { nil }
        }
        for await _ in secondCheck.stream {}
        releaseFailure.continuation.finish()
        #expect(await allowed.value == .allowed)
        #expect(await denied.value == .unavailable)
        #expect(calls == 2)
    }

    @Test func invalidUpdateMetadataHidesTheOfferWithoutLockingTheInstalledWorkspace() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let manifestText = String(decoding: manifest(latest: true), as: UTF8.self)
        for invalid in [#""unknown""#, "-1", "9007199254740992"] {
            let data = Data(manifestText.replacingOccurrences(of: #""sequence":2,"#,
                with: #""sequence":2,"source_revision":\#(invalid),"#).utf8)
            let gate = ReleaseGate(buildID: Self.id, folder: dir, fetch: { data })
            #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
            #expect(gate.availableUpdate == nil)
            // The build is still approved: its offer is unknown, not withdrawn.
            #expect(!gate.updateChecked)
            #expect(gate.unreadableUpdateBuildID == Self.other)
            #expect(throws: (any Error).self) {
                try ReleaseGate.sourceUpdate(in: data, version: "0.1.0", revision: 1)
            }
        }
        // Readable metadata on the same manifest is a checked offer again.
        let readable = Data(manifestText.replacingOccurrences(of: #""sequence":2,"#,
            with: #""sequence":2,"source_revision":42,"#).utf8)
        let gate = ReleaseGate(buildID: Self.id, folder: dir, fetch: { readable })
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        #expect(gate.availableUpdate?.sourceRevision == 42)
        #expect(gate.updateChecked)
        #expect(gate.unreadableUpdateBuildID == nil)
    }

    @Test func newerApprovedBuildWithSameVersionIsAnOptionalUpdate() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = String(decoding: manifest(latest: true), as: UTF8.self)
            .replacingOccurrences(of: "0.1.1", with: "0.1.0")
        let gate = ReleaseGate(buildID: Self.id, folder: dir, fetch: { Data(data.utf8) })
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        let update = try #require(gate.availableUpdate)
        #expect(update.buildID == Self.other)
        #expect(update.sequence == 2)
        #expect(update.version == "0.1.0")
        #expect(update.tag == "v0.1.0-beta.1")
        #expect(update.downloadURL == currentDownload)
    }

    @Test func pendingDownloadHidesUpdateEvenWithAnExistingStatusRecord() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = Locked(manifest(latest: true))
        let original = ReleaseGate(buildID: Self.id, folder: dir, fetch: { body.value })
        #expect(await original.check(offlineDeadline: { nil }) == .allowed)
        #expect(original.availableUpdate != nil)
        let recordURL = dir.appendingPathComponent("status.json")
        let record = try Data(contentsOf: recordURL)
        #expect(!String(decoding: record, as: UTF8.self).contains("pending_download"))

        let response = String(decoding: body.value, as: UTF8.self)
        body.value = Data(response.replacingOccurrences(of: #""format":1,"#,
            with: #""format":1,"pending_download":{"action":"promote"},"#).utf8)
        let reopened = ReleaseGate(buildID: Self.id, folder: dir, fetch: { body.value })
        #expect(await reopened.check(offlineDeadline: { nil }) == .allowed)
        #expect(reopened.availableUpdate == nil)
        body.value = manifest(2, latest: true)
        #expect(await reopened.check(offlineDeadline: { nil }) == .allowed)
        #expect(reopened.availableUpdate != nil)
    }

    @Test("a failed fetch is told apart from a manifest that offers nothing")
    func aFailedFetchLeavesTheUpdateUnchecked() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = Locked<Result<Data, Error>>(.success(manifest(1, latest: true)))
        let gate = ReleaseGate(buildID: Self.id, folder: dir, fetch: { try body.value.get() })
        #expect(!gate.updateChecked)
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        #expect(gate.availableUpdate?.buildID == Self.other)
        #expect(gate.updateChecked)
        // A timeout keeps the offline permit, and the offer is unknown rather than withdrawn.
        body.value = .failure(URLError(.timedOut))
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .allowed)
        #expect(gate.availableUpdate == nil)
        #expect(!gate.updateChecked)
        #expect(gate.unreadableUpdateBuildID == nil)
        // A manifest read during a download switch offers nothing, and that is known.
        body.value = .success(Data(String(decoding: manifest(2, latest: true), as: UTF8.self)
            .replacingOccurrences(of: #""format":1,"#, with: #""format":1,"pending_download":{"action":"promote"},"#).utf8))
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        #expect(gate.availableUpdate == nil)
        #expect(gate.updateChecked)
        // A refused reply is not a reading either.
        body.value = .success(Data("{}".utf8))
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .unavailable)
        #expect(!gate.updateChecked)
    }

    @Test func offlineStaleAndWithdrawnChecksHideTheOptionalUpdate() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = Locked<Result<Data, Error>>(.success(manifest(2, latest: true)))
        let gate = ReleaseGate(buildID: Self.id, folder: dir, fetch: { try body.value.get() })
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        #expect(gate.availableUpdate != nil)
        body.value = .failure(URLError(.notConnectedToInternet))
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .allowed)
        #expect(gate.availableUpdate == nil)
        body.value = .success(manifest(2, latest: true))
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        #expect(gate.availableUpdate != nil)
        body.value = .success(manifest(latest: true))
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .unavailable)
        #expect(gate.availableUpdate == nil)
        body.value = .success(manifest(2, latest: true))
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        #expect(gate.availableUpdate != nil)
        body.value = .success(manifest(3, status: "withdrawn", latest: true))
        #expect(await gate.check(offlineDeadline: { nil }) == .updateRequired(replacement: currentDownload))
        #expect(gate.availableUpdate == nil)
    }

    @Test func currentOrOlderApprovedBuildIsNotAnUpdate() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let current = String(decoding: manifest(latest: true), as: UTF8.self)
            .replacingOccurrences(of: #""status":"candidate""#, with: #""status":"approved","tag":"v0.1.0""#)
        let body = Locked(Data(current.utf8))
        let gate = ReleaseGate(buildID: Self.other, folder: dir, fetch: { body.value })
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        #expect(gate.availableUpdate == nil)
        body.value = Data(current
            .replacingOccurrences(of: #""revision":1"#, with: #""revision":2"#)
            .replacingOccurrences(of: #""latest_approved":"\#(Self.other)""#, with: #""latest_approved":"\#(Self.id)""#)
            .utf8)
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        #expect(gate.availableUpdate == nil)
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

/// The release withdrawal drill: the catalogs that `scripts/test_mac_release_channel.py`
/// publishes with the channel tool, read by installed builds. The website's
/// download test reads the same files.
@MainActor
struct ReleaseWithdrawalDrillTests {
    struct Step: Decodable {
        let catalog: String
        let download: String?
        let apps: [String: String]
    }

    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("scripts/fixtures/release-withdrawal")
    static let one = "00000000-0000-4000-8000-000000000001"
    static let two = "00000000-0000-4000-8000-000000000002"

    let steps: [Step]

    init() throws {
        struct Drill: Decodable { let steps: [Step] }
        steps = try JSONDecoder().decode(Drill.self, from: Data(contentsOf: Self.folder.appendingPathComponent("drill.json"))).steps
    }

    func catalog(_ name: String) throws -> Data {
        try Data(contentsOf: Self.folder.appendingPathComponent(name))
    }

    func catalog(startingWith prefix: String) throws -> Data {
        try catalog(#require(steps.first { $0.catalog.hasPrefix(prefix) }).catalog)
    }

    static func decision(_ name: String) -> ReleaseDecision? {
        switch name {
        case "allowed": .allowed
        case "unavailable": .unavailable
        case "update-required": .updateRequired(replacement: nil)
        case "update-required-with-replacement": .updateRequired(replacement: ReleaseGate.downloadURL)
        default: nil
        }
    }

    /// What the packaged API and sweep read (`Leverage::ReleasePermit`).
    static func permit(in dir: URL) throws -> (build: String, usable: Bool, open: Bool) {
        let record = try #require(JSONSerialization.jsonObject(
            with: Data(contentsOf: dir.appendingPathComponent("status.json"))) as? [String: Any])
        let start = try #require(record["verified_at"] as? Double)
        let until = try #require(record["permit_until"] as? Double)
        #expect(until <= start + 604800)
        return (try #require(record["build_id"] as? String), try #require(record["usable_offline"] as? Bool),
                until > Date().timeIntervalSince1970)
    }

    @Test func installedBuildsFollowEveryPublishedStep() async throws {
        #expect(steps.count == 8)
        for build in try #require(steps.first).apps.keys.sorted() {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let body = Locked(Data())
            let installed = ReleaseGate(buildID: build, folder: dir, fetch: { body.value })
            for step in steps {
                body.value = try catalog(step.catalog)
                let name = try #require(step.apps[build])
                let expected = try #require(Self.decision(name))
                let decision = await installed.check(offlineDeadline: { nil })
                #expect(decision == expected, "\(build) at \(step.catalog)")
                let permit = try Self.permit(in: dir)
                #expect(permit.build == build)
                #expect(permit.usable == (decision == .allowed) && permit.open == (decision == .allowed))

                // A first install of the same build reads the same decision from this one catalog.
                let fresh = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: fresh) }
                let data = body.value
                let first = ReleaseGate(buildID: build, folder: fresh, fetch: { data })
                #expect(await first.check(offlineDeadline: { nil }) == expected, "first install of \(build) at \(step.catalog)")
            }
        }
    }

    @Test func aWithdrawnBuildStaysWithdrawnOnceSeen() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let replaced = try catalog(startingWith: "05-")
        let body = Locked(replaced)
        let gate = ReleaseGate(buildID: Self.one, folder: dir, fetch: { body.value })
        let update = ReleaseDecision.updateRequired(replacement: ReleaseGate.downloadURL)
        #expect(await gate.check(offlineDeadline: { nil }) == update)

        // A later catalog that lists the withdrawn build as approved again is refused.
        var forged = try #require(JSONSerialization.jsonObject(with: replaced) as? [String: Any])
        forged["revision"] = (forged["revision"] as? Int ?? 0) + 1
        forged["builds"] = (forged["builds"] as? [[String: Any]])?.map { build in
            build["id"] as? String == Self.one ? build.merging(["status": "approved"]) { $1 } : build
        }
        body.value = try JSONSerialization.data(withJSONObject: forged)
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == update)
        // So is the catalog from before the withdrawal, and an outage.
        body.value = try catalog(startingWith: "02-")
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == update)
        let offline = ReleaseGate(buildID: Self.one, folder: dir, fetch: { throw URLError(.notConnectedToInternet) })
        #expect(await offline.check(offlineDeadline: { .distantFuture }) == update)
        #expect(try Self.permit(in: dir).usable == false)
    }

    @Test func unreachableOrMalformedManifestUsesOnlyTheCachedPermit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        struct NotFound: Error {}
        let now = Locked(Date(timeIntervalSince1970: 1_800_000_000))
        let published = try catalog(startingWith: "05-")
        let reply = Locked<Result<Data, Error>>(.success(published))
        let gate = ReleaseGate(buildID: Self.two, folder: dir, now: { now.value }, elapsed: { 1 },
                               fetch: { try reply.value.get() })
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)

        // An outage keeps the cached permit within both the release week and the owner's allowance.
        reply.value = .failure(URLError(.notConnectedToInternet))
        #expect(await gate.check(offlineDeadline: { nil }) == .unavailable)
        let ownerEnd = now.value.addingTimeInterval(3600)
        #expect(await gate.check(offlineDeadline: { ownerEnd }) == .allowed)
        #expect(gate.deadline == ownerEnd)
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .allowed)
        #expect(gate.deadline == now.value.addingTimeInterval(604800))
        #expect(try Self.permit(in: dir).usable)

        // A malformed, stale or missing manifest ends the cached permit until a valid one arrives.
        for bad: Result<Data, Error> in [.success(Data("{\"format\":1".utf8)), .success(Data("{}".utf8)),
                                         .success(try catalog(startingWith: "04-")), .failure(NotFound())] {
            reply.value = .success(published)
            #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
            reply.value = bad
            #expect(await gate.check(offlineDeadline: { .distantFuture }) == .unavailable)
            #expect(gate.deadline == nil)
            #expect(try Self.permit(in: dir).usable == false)
            reply.value = .failure(URLError(.timedOut))
            #expect(await gate.check(offlineDeadline: { .distantFuture }) == .unavailable)
        }

        // The cached permit lasts the release week and no longer.
        reply.value = .success(published)
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        reply.value = .failure(URLError(.timedOut))
        now.value.addTimeInterval(604799)
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .allowed)
        now.value.addTimeInterval(1)
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .unavailable)
        #expect(try Self.permit(in: dir).open == false)
    }
}
