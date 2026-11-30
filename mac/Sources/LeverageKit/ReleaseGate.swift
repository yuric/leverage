import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum ReleaseDecision: Equatable, Sendable {
    case allowed, unavailable, updateRequired(replacement: URL?)
}

/// The same atomic record that the Mac caches is mounted read-only by the packaged API.
@MainActor
public final class ReleaseGate {
    public static let manifestURL = URL(string: "https://ageoflever.com/.well-known/leverage-releases.json")!
    public static let helpURL = URL(string: "https://ageoflever.com/help.html")!
    private static let lifetime: TimeInterval = 7 * 24 * 3600

    private struct Manifest: Codable, Equatable {
        struct Build: Codable, Equatable {
            enum Status: String, Codable { case candidate, approved, withdrawn }
            let id: String
            let version: String
            let sequence: Int
            let status: Status
            let tag: String?

            var downloadURL: URL? {
                guard let tag, tag.utf8.count <= 80,
                      tag.range(of: #"\Av[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?\z"#,
                                options: .regularExpression) != nil else { return nil }
                return URL(string: "https://github.com/yuric/leverage/releases/download/\(tag)/Leverage-macOS-arm64.dmg")
            }
        }
        let format: Int
        let revision: Int
        let minimum_safe_sequence: Int
        let latest_approved: String?
        let builds: [Build]

        func validate() throws {
            guard format == 1, revision > 0, minimum_safe_sequence > 0,
                  Set(builds.map(\.id)).count == builds.count, Set(builds.map(\.sequence)).count == builds.count,
                  Set(builds.compactMap(\.tag)).count == builds.compactMap(\.tag).count,
                  builds.allSatisfy({ UUID(uuidString: $0.id)?.uuidString.lowercased() == $0.id &&
                      $0.sequence > 0 && !$0.version.isEmpty && ($0.tag == nil || $0.downloadURL != nil) &&
                      ($0.status != .approved || $0.downloadURL != nil) }) else { throw Failure.invalid }
            if let latest_approved {
                guard builds.contains(where: { $0.id == latest_approved && $0.status == .approved &&
                    $0.sequence >= minimum_safe_sequence }) else { throw Failure.invalid }
            }
        }

        func decision(for id: String) -> ReleaseDecision {
            guard let build = builds.first(where: { $0.id == id }) else { return .unavailable }
            guard build.status != .withdrawn, build.sequence >= minimum_safe_sequence else {
                return .updateRequired(replacement: builds.first(where: { $0.id == latest_approved })?.downloadURL)
            }
            return .allowed
        }
    }

    private struct Record: Codable {
        let manifest: Manifest
        let build_id: String
        let verified_at: TimeInterval
        var clock: HostedLeaseClock
        var remaining: TimeInterval
        var permit_until: TimeInterval
        var usable_offline: Bool
    }

    private enum Failure: Error { case temporary, invalid }
    private let buildID: String
    private let folder: URL
    private let now: @MainActor () -> Date
    private let elapsed: @MainActor () -> TimeInterval
    private let boot: UUID
    private let fetch: @MainActor () async throws -> Data
    public private(set) var deadline: Date?
    private var recordURL: URL { folder.appendingPathComponent("status.json") }

    public nonisolated convenience init(buildID: String, folder: URL) {
        self.init(buildID: buildID, folder: folder, now: Date.init, fetch: Self.fetchManifest)
    }

    nonisolated init(buildID: String, folder: URL, now: @escaping @MainActor () -> Date = Date.init,
                     elapsed: @escaping @MainActor () -> TimeInterval = HostedLeaseClock.elapsed,
                     boot: UUID = HostedLeaseClock.bootID,
                     fetch: @escaping @MainActor () async throws -> Data) {
        self.buildID = buildID
        self.folder = folder
        self.now = now
        self.elapsed = elapsed
        self.boot = boot
        self.fetch = fetch
    }

    public func check(offlineDeadline: () -> Date?) async -> ReleaseDecision {
        let result: Result<Data, Error>
        do { result = .success(try await fetch()) } catch { result = .failure(error) }
        guard !Task.isCancelled else { return .unavailable }
        let clock = HostedLeaseClock(boot: boot, wall: now(), uptime: elapsed())
        let current = clock.wall.timeIntervalSince1970
        var record: Record?
        do {
            if FileManager.default.fileExists(atPath: recordURL.path) {
                record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: recordURL))
                try record?.manifest.validate()
            }
        } catch {
            // A corrupt cache gives no offline permission. A fresh response can repair it.
            record = nil
        }
        do {
            let manifest = try JSONDecoder().decode(Manifest.self, from: result.get())
            try manifest.validate()
            if let previous = record?.manifest {
                guard manifest.revision >= previous.revision,
                      manifest.revision != previous.revision || manifest == previous else { throw Failure.invalid }
                let entries = Dictionary(uniqueKeysWithValues: manifest.builds.map { ($0.id, $0) })
                guard manifest.minimum_safe_sequence >= previous.minimum_safe_sequence,
                      previous.builds.allSatisfy({ old in
                          guard let next = entries[old.id] else { return false }
                          return old.sequence == next.sequence && old.version == next.version &&
                              (old.tag == nil || old.tag == next.tag) &&
                              (old.status != .withdrawn || next.status == .withdrawn)
                      }) else { throw Failure.invalid }
            }
            let decision = manifest.decision(for: buildID)
            try save(Record(manifest: manifest, build_id: buildID, verified_at: current,
                            clock: clock, remaining: Self.lifetime,
                            permit_until: decision == .allowed ? current + Self.lifetime : 0,
                            usable_offline: decision == .allowed))
            return decision
        } catch {
            if var prior = record {
                let known = prior.manifest.decision(for: buildID)
                if case .updateRequired = known {
                    prior.permit_until = 0
                    try? save(prior)
                    return known
                }
                let transient = (error as? URLError).map(HTTPTransport.isTransient) == true || error as? Failure == .temporary
                let wallDelta = clock.wall.timeIntervalSince(prior.clock.wall)
                let uptimeDelta = clock.boot == prior.clock.boot ? clock.uptime - prior.clock.uptime : 0
                prior.remaining = max(0, min(prior.verified_at + Self.lifetime - current,
                                             prior.remaining - max(0, wallDelta, uptimeDelta)))
                prior.clock = clock
                if transient, prior.usable_offline, prior.build_id == buildID, known == .allowed,
                   current >= prior.verified_at, let ownerEnd = offlineDeadline()?.timeIntervalSince1970 {
                    let end = min(current + prior.remaining, ownerEnd)
                    if current < end {
                        prior.permit_until = end
                        do { try save(prior); return .allowed } catch { /* fail closed below */ }
                    }
                }
                prior.permit_until = 0
                if !transient { prior.usable_offline = false }
                try? save(prior)
            }
            if record == nil { try? FileManager.default.removeItem(at: recordURL) }
            deadline = nil
            return .unavailable
        }
    }

    private func save(_ record: Record) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: recordURL, options: .atomic)
        deadline = record.permit_until > 0 ? Date(timeIntervalSince1970: record.permit_until) : nil
    }

    private static func fetchManifest() async throws -> Data {
        var request = URLRequest(url: manifestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await HTTPTransport.uncachedSession.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url == manifestURL else { throw Failure.invalid }
        if (500...599).contains(http.statusCode) || http.statusCode == 429 { throw Failure.temporary }
        guard http.statusCode == 200 else { throw Failure.invalid }
        guard data.count <= 1024 * 1024 else { throw Failure.invalid }
        return data
    }
}
