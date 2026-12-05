import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum ReleaseDecision: Equatable, Sendable {
    case allowed, unavailable, updateRequired(replacement: URL?)
}

public struct ReleaseUpdate: Equatable, Sendable {
    public let buildID: String
    public let version: String
    public let tag: String
    public let sequence: Int
    public let sourceRevision: Int?

    public init(buildID: String, version: String, tag: String, sequence: Int, sourceRevision: Int? = nil) {
        self.buildID = buildID
        self.version = version
        self.tag = tag
        self.sequence = sequence
        self.sourceRevision = sourceRevision
    }

    public var downloadURL: URL { ReleaseGate.downloadURL }
}

/// The same atomic record that the Mac caches is mounted read-only by the packaged API.
@MainActor
public final class ReleaseGate {
    public static let manifestURL = URL(string: "https://ageoflever.com/.well-known/leverage-releases.json")!
    public nonisolated static let downloadURL = URL(string: "https://ageoflever.com/download/mac")!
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

            var hasReleaseTag: Bool {
                guard let tag, tag.utf8.count <= 80 else { return false }
                return tag.range(of: #"\Av[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?\z"#,
                                 options: .regularExpression) != nil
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
                      $0.sequence > 0 && !$0.version.isEmpty && ($0.tag == nil || $0.hasReleaseTag) &&
                      ($0.status != .approved || $0.hasReleaseTag) }) else { throw Failure.invalid }
            if let latest_approved {
                guard builds.contains(where: { $0.id == latest_approved && $0.status == .approved &&
                    $0.sequence >= minimum_safe_sequence }) else { throw Failure.invalid }
            }
        }

        func decision(for id: String) -> ReleaseDecision {
            guard let build = builds.first(where: { $0.id == id }) else { return .unavailable }
            guard build.status != .withdrawn, build.sequence >= minimum_safe_sequence else {
                return .updateRequired(replacement: latest_approved == nil ? nil : ReleaseGate.downloadURL)
            }
            return .allowed
        }
    }

    // An in-flight download switch is relevant only to the advisory from a
    // fresh response. The cached manifest keeps its existing shape and equality.
    private struct ManifestResponse: Decodable {
        private enum CodingKeys: String, CodingKey { case pending_download, builds }
        private struct SourceBuild: Decodable {
            let id: String
            let source_revision: Int?
        }

        let manifest: Manifest
        let approvedUpdate: ReleaseUpdate?
        /// The latest approved build is offered, but its updater fields cannot be read: the
        /// offer is unknown, not withdrawn.
        private(set) var approvedUpdateUnreadable = false

        init(from decoder: any Decoder) throws {
            manifest = try Manifest(from: decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // The optional source revision is only meaningful online. Older
            // apps already cached these manifests without that release metadata.
            let latestID = manifest.latest_approved
            let pending = try container.contains(.pending_download) && !container.decodeNil(forKey: .pending_download)
            if !pending,
               let row = manifest.builds.first(where: { $0.id == latestID }), let tag = row.tag {
                // Optional updater fields cannot revoke access to a workspace
                // whose existing release permit is otherwise valid.
                guard let sources = try? container.decode([SourceBuild].self, forKey: .builds),
                      let source = sources.first(where: { $0.id == row.id }),
                      source.source_revision.map({ (1...9_007_199_254_740_991).contains($0) }) ?? true else {
                    approvedUpdate = nil
                    approvedUpdateUnreadable = true
                    return
                }
                let revision = source.source_revision
                approvedUpdate = ReleaseUpdate(buildID: row.id, version: row.version, tag: tag,
                                               sequence: row.sequence, sourceRevision: revision)
            } else {
                approvedUpdate = nil
            }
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
    private let stagedManifest: Bool
    private let now: @MainActor () -> Date
    private let elapsed: @MainActor () -> TimeInterval
    private let boot: UUID
    private let fetch: @MainActor () async throws -> Data
    private var fetchInProgress: Task<Result<Data, Error>, Never>?
    private var fetchGeneration = 0
    public private(set) var deadline: Date?
    public private(set) var availableUpdate: ReleaseUpdate?
    /// Whether the last check read a valid manifest. After a fetch that failed or was
    /// refused it is false, and a nil `availableUpdate` then means the offer could not be
    /// checked, not that none stands.
    public private(set) var updateChecked = false
    /// When the last check read a valid manifest whose newer approved build has updater
    /// fields that cannot be read, that build's ID. Nil after a fetch that failed or was
    /// refused, and after a check that read the offer.
    public private(set) var unreadableUpdateBuildID: String?
    private var recordURL: URL { folder.appendingPathComponent("status.json") }
    /// The folder of the record this gate writes and the packaged API reads.
    public var recordFolder: URL { folder }

    public nonisolated convenience init(buildID: String, folder: URL) {
        self.init(buildID: buildID, folder: folder, now: Date.init, fetch: Self.fetchManifest)
    }

    #if LEVERAGE_MANAGED_CANDIDATE
    #if LEVERAGE_PUBLIC_RELEASE || LEVERAGE_GUEST_REHEARSAL
    #error("An installed staging candidate cannot be a public release or a driven rehearsal.")
    #endif
    public nonisolated convenience init(stagedBuildID: String, folder: URL, manifest: URL) {
        self.init(buildID: stagedBuildID, folder: folder, stagedManifest: true, fetch: { try Data(contentsOf: manifest) })
    }
    #endif

    nonisolated init(buildID: String, folder: URL, now: @escaping @MainActor () -> Date = Date.init,
                     elapsed: @escaping @MainActor () -> TimeInterval = HostedLeaseClock.elapsed,
                     boot: UUID = HostedLeaseClock.bootID, stagedManifest: Bool = false,
                     fetch: @escaping @MainActor () async throws -> Data) {
        self.buildID = buildID
        self.folder = folder
        self.stagedManifest = stagedManifest
        self.now = now
        self.elapsed = elapsed
        self.boot = boot
        self.fetch = fetch
    }

    public func check(offlineDeadline: () -> Date?) async -> ReleaseDecision {
        while !Task.isCancelled {
            let task: Task<Result<Data, Error>, Never>
            if let current = fetchInProgress {
                task = current
            } else {
                task = Task { [fetch] in
                    do { return .success(try await fetch()) } catch { return .failure(error) }
                }
                fetchGeneration += 1
                fetchInProgress = task
            }
            let generation = fetchGeneration
            let result = await task.value
            // A newer fetch may already have started while another waiter was
            // resuming. Join it before allowing an older result to touch the permit.
            guard generation == fetchGeneration else { continue }
            fetchInProgress = nil
            guard !Task.isCancelled else {
                updateChecked = false
                unreadableUpdateBuildID = nil
                return .unavailable
            }
            // Share the network response only. Each caller supplies its own
            // deadline and the permit is evaluated under the current clock.
            return apply(result, offlineDeadline: offlineDeadline)
        }
        updateChecked = false
        unreadableUpdateBuildID = nil
        return .unavailable
    }

    private func apply(_ result: Result<Data, Error>, offlineDeadline: () -> Date?) -> ReleaseDecision {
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
            let response = try JSONDecoder().decode(ManifestResponse.self, from: result.get())
            let manifest = response.manifest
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
            var allowedUntil = current + Self.lifetime
            #if LEVERAGE_MANAGED_CANDIDATE
            // The private candidate ships its own signed, short-lived manifest.
            // Bound the API record as well as the Mac's decision to that expiry.
            if stagedManifest {
                guard let staged = try JSONSerialization.jsonObject(with: result.get()) as? [String: Any],
                      let expiry = staged["staging_expires_at"] as? Double, current < expiry else { throw Failure.invalid }
                allowedUntil = min(allowedUntil, expiry)
            }
            #endif
            let decision = manifest.decision(for: buildID)
            try save(Record(manifest: manifest, build_id: buildID, verified_at: current,
                            clock: clock, remaining: Self.lifetime,
                            permit_until: decision == .allowed ? allowedUntil : 0,
                            usable_offline: decision == .allowed))
            if decision == .allowed, let target = response.approvedUpdate,
               let installed = manifest.builds.first(where: { $0.id == buildID }), installed.sequence < target.sequence {
                availableUpdate = target
            } else {
                availableUpdate = nil
            }
            // A newer approved build whose updater fields cannot be read is not a withdrawal.
            let newerUnreadable = response.approvedUpdateUnreadable &&
                manifest.builds.first(where: { $0.id == manifest.latest_approved }).map { latest in
                    manifest.builds.contains { $0.id == buildID && $0.sequence < latest.sequence }
                } == true
            updateChecked = !newerUnreadable
            unreadableUpdateBuildID = newerUnreadable ? manifest.latest_approved : nil
            return decision
        } catch {
            availableUpdate = nil
            updateChecked = false
            unreadableUpdateBuildID = nil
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
        #if LEVERAGE_MANAGED_CANDIDATE
        if stagedManifest {
            // The guest sees only this directory, read-only. Its unprivileged
            // Rails UID must be able to read it even under a private host umask.
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        }
        #endif
        try JSONEncoder().encode(record).write(to: recordURL, options: .atomic)
        #if LEVERAGE_MANAGED_CANDIDATE
        if stagedManifest {
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: recordURL.path)
        }
        #endif
        deadline = record.permit_until > 0 ? Date(timeIntervalSince1970: record.permit_until) : nil
    }

    /// Source builds only report new releases. They never write a release permit.
    /// It throws when the manifest could not be fetched or read, so that a failed check
    /// is not taken for a release that is no longer offered.
    public static func sourceUpdate(version: String, revision: Int?) async throws -> ReleaseUpdate? {
        try await sourceUpdate(in: fetchManifest(), version: version, revision: revision)
    }

    static func sourceUpdate(in data: Data, version: String, revision: Int?) throws -> ReleaseUpdate? {
        let response = try JSONDecoder().decode(ManifestResponse.self, from: data)
        try response.manifest.validate()
        // An approved build whose updater fields cannot be read is unknown, not withdrawn.
        if response.approvedUpdateUnreadable { throw Failure.invalid }
        guard let target = response.approvedUpdate else { return nil }
        if let revision, let newer = target.sourceRevision {
            return newer > revision ? target : nil
        }
        // A source archive or a legacy release can lack the main-branch
        // revision. Only a strictly higher three-part version proves an update.
        func components(_ text: String) -> [UInt]? {
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            let values = parts.compactMap { UInt($0) }
            return parts.count == 3 && values.count == 3 ? values : nil
        }
        guard let installed = components(version), let offered = components(target.version),
              installed.lexicographicallyPrecedes(offered) else { return nil }
        return target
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
