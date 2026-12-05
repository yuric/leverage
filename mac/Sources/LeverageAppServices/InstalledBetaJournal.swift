#if LEVERAGE_PUBLIC_RELEASE && os(macOS)
import CryptoKit
import Darwin
import Foundation

struct ImportIdentity: Codable, Equatable {
    let engine, volume, created: String
}

struct ImportWatermark: Codable, Equatable {
    let id: String
    let count, last: Int
}

struct ImportDestination: Codable, Equatable {
    let version: Int
    var schema, system_identifier, database, build: String
    /// The destination's migrations, oldest first, whose digest is `schema`.
    var migrations: [String]?
    var generation, sha256, stage_id: String?
    var profile: Self {
        var value = self
        value.generation = nil
        value.sha256 = nil
        value.stage_id = nil
        return value
    }

    static func isDigest(_ value: String?) -> Bool {
        guard let value else { return false }
        return value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// The digest of a list of migrations, as api/lib/leverage/runtime_handoff.rb makes it.
    static func schema(of migrations: [String]) -> String {
        SHA256.hash(data: Data((migrations.joined(separator: "\n") + "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct ImportCheckpoint: Codable {
    let version: Int
    let support, project: String
    let identity: ImportIdentity
    var phase: String
    let env_sha256: String
    let target: ImportDestination
    var generation: String?
    var sha256: String?
    var workspaces: [ImportWatermark]?
    var destination: ImportDestination?
}

protocol BetaImportBackend {
    var project: String { get }
    var identity: ImportIdentity { get }
    /// Refuses a beta whose migrations are not the destination's or the earliest of them.
    func preflight(migrations: [String]) throws
    func freeze(to archive: URL) throws -> [ImportWatermark]
    func retire(expected: [ImportWatermark]) throws
    func checkRetired() throws
}

/// Compatible with scripts/beta_runtime_cutover.py and bin/restore. The app
/// holds the shared support folder's AppLock for the entire operation, so
/// the beta app cannot open meanwhile.
struct InstalledBetaJournal {
    let selection: InstalledBetaImport
    let backend: any BetaImportBackend
    private var work: URL { selection.work }
    private var env: URL { selection.source.appendingPathComponent("server/.env") }
    private var held: URL { work.appendingPathComponent("original.env") }
    var archive: URL { work.appendingPathComponent("source.dump") }
    var file: URL { work.appendingPathComponent("state.json") }
    private let fm = FileManager.default

    private func refuse(_ condition: Bool, _ reason: String) throws {
        if !condition { throw ImportFailure(reason) }
    }

    private func load() throws -> ImportCheckpoint? {
        if !fm.fileExists(atPath: work.path) { return nil }
        try refuse(InstalledBetaImport.folder(work), "The source checkpoint directory changed.")
        if !fm.fileExists(atPath: file.path) {
            // A crash while saving the first checkpoint leaves only its
            // unpublished temporary file or partial export.
            for name in try fm.contentsOfDirectory(atPath: work.path) {
                try refuse(UUID(uuidString: name) != nil || ["source.partial", "state.partial"].contains(name),
                           "The source checkpoint is incomplete.")
                try fm.removeItem(at: work.appendingPathComponent(name))
            }
            return nil
        }
        try refuse(InstalledBetaImport.regular(file), "The source checkpoint changed.")
        let state = try JSONDecoder().decode(ImportCheckpoint.self, from: Data(contentsOf: file))
        try refuse(state.version == 1 && state.support == selection.source.path && state.project == backend.project,
                   "The journal belongs to a different beta workspace.")
        try refuse(state.identity == backend.identity, "The original beta engine or volume changed.")
        try refuse(["preparing", "exported", "fenced", "handed-off", "cancelling", "cancelled"].contains(state.phase),
                   "The source checkpoint is unknown.")
        if InstalledBetaImport.folder(held) {
            try refuse(InstalledBetaImport.regular(env) && (try fm.contentsOfDirectory(atPath: held.path)).isEmpty,
                       "The saved beta environment changed.")
            try fm.removeItem(at: held)
            try InstalledBetaImport.sync(work)
        }
        return state
    }

    private func save(_ state: inout ImportCheckpoint, _ phase: String) throws {
        state.phase = phase
        try InstalledBetaImport.save(JSONEncoder().encode(state), to: file)
    }

    private func exchange() throws {
        guard renamex_np(env.path, held.path, UInt32(RENAME_SWAP)) == 0 else { throw POSIXError(.EIO) }
        try InstalledBetaImport.sync(env.deletingLastPathComponent())
        try InstalledBetaImport.sync(work)
    }

    private func checkFence(_ state: ImportCheckpoint) throws {
        try refuse(InstalledBetaImport.folder(env) && (try fm.contentsOfDirectory(atPath: env.path)).isEmpty,
                   "The retired beta environment changed.")
        try refuse(try InstalledBetaImport.digest(held) == state.env_sha256, "The saved beta environment changed.")
    }

    func prepare(_ target: ImportDestination) throws -> ImportCheckpoint {
        try refuse(target.version == 1 && target == target.profile && ImportDestination.isDigest(target.schema)
                   && target.migrations.map(ImportDestination.schema(of:)) == target.schema
                   && !target.system_identifier.isEmpty && target.system_identifier.allSatisfy(\.isNumber)
                   && target.database == "leverage_production" && !target.build.isEmpty,
                   "The native workspace returned an invalid database profile.")
        var state = try load()
        try refuse(state?.phase != "cancelling", "Finish restoring the original beta before importing again.")
        if !InstalledBetaImport.regular(held) {
            try refuse(!fm.fileExists(atPath: held.path) && state?.phase != "handed-off" && state?.phase != "fenced",
                       "The source's durable fence is missing.")
            try backend.preflight(migrations: target.migrations ?? [])
            try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try InstalledBetaImport.sync(selection.source)
            var fresh = ImportCheckpoint(version: 1, support: selection.source.path, project: backend.project,
                                         identity: backend.identity, phase: "preparing", env_sha256: try InstalledBetaImport.digest(env),
                                         target: target)
            try save(&fresh, "preparing")
            let partial = work.appendingPathComponent("source.partial")
            if fm.fileExists(atPath: partial.path) { try fm.removeItem(at: partial) }
            guard fm.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw POSIXError(.EIO)
            }
            defer { try? fm.removeItem(at: partial) }
            // Quitting stops here, between steps, or ends the running Docker command.
            try Task.checkCancellation()
            fresh.workspaces = try backend.freeze(to: partial)
            try refuse(fresh.workspaces?.isEmpty == false, "No populated source workspace was found.")
            try InstalledBetaImport.sync(partial)
            fresh.sha256 = try InstalledBetaImport.digest(partial)
            let generation = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
            fresh.generation = generation
            guard rename(partial.path, archive.path) == 0 else { throw POSIXError(.EIO) }
            try save(&fresh, "exported")
            try Task.checkCancellation()
            try fm.createDirectory(at: held, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try exchange()
            state = fresh
        }
        guard var frozen = state, let marks = frozen.workspaces else { throw ImportFailure("The fenced export is incomplete.") }
        try refuse(frozen.target == target, "This source was prepared for another destination.")
        try checkFence(frozen)
        try refuse(try InstalledBetaImport.digest(archive) == frozen.sha256, "The final beta archive changed.")
        if frozen.phase == "exported" {
            try Task.checkCancellation()
            try backend.retire(expected: marks)
            try backend.checkRetired()
            try save(&frozen, "fenced")
        } else {
            try refuse(["fenced", "handed-off"].contains(frozen.phase), "The source checkpoint is incomplete.")
            try backend.checkRetired()
        }
        return frozen
    }

    func handoff(_ receipt: ImportDestination) throws -> ImportCheckpoint {
        guard var state = try load(), ["fenced", "handed-off"].contains(state.phase) else {
            throw ImportFailure("The beta source is not fenced.")
        }
        try checkFence(state)
        try backend.checkRetired()
        try refuse(try InstalledBetaImport.digest(archive) == state.sha256, "The final beta archive changed.")
        try refuse(receipt.profile == state.target && receipt.generation == state.generation && receipt.sha256 == state.sha256
                   && ImportDestination.isDigest(receipt.stage_id), "The receipt belongs to another restore.")
        if state.phase == "handed-off" {
            try refuse(state.destination == receipt, "The source handed off to another restore.")
        } else {
            state.destination = receipt
            try save(&state, "handed-off")
        }
        return state
    }

    static let settingsParked = "The beta's settings are parked. Open Docker Desktop to restore them, then choose Try again."

    /// Before the beta's environment is parked, the beta can already
    /// reopen. Records the cancellation without Docker, as
    /// scripts/beta_runtime_cutover.py does for an unparked cancel.
    static func cancelUnparked(_ selection: InstalledBetaImport) throws {
        let work = selection.work, file = work.appendingPathComponent("state.json")
        let env = selection.source.appendingPathComponent("server/.env"), held = work.appendingPathComponent("original.env")
        guard !InstalledBetaImport.regular(held), InstalledBetaImport.regular(env) else {
            throw ImportFailure(settingsParked)
        }
        if InstalledBetaImport.folder(held) {
            // Interrupted before the exchange: the beta's own .env is still in place.
            try FileManager.default.removeItem(at: held)
            try InstalledBetaImport.sync(work)
        }
        guard InstalledBetaImport.regular(file) else { return }
        var state = try JSONDecoder().decode(ImportCheckpoint.self, from: Data(contentsOf: file))
        guard state.version == 1, state.support == selection.source.path else { throw ImportFailure("The journal belongs to a different beta workspace.") }
        guard !["fenced", "handed-off"].contains(state.phase) else { throw ImportFailure("The beta's fence is incomplete. Keep both folders and contact support.") }
        if state.phase == "cancelled" { return }
        state.phase = "cancelled"
        try InstalledBetaImport.save(JSONEncoder().encode(state), to: file)
    }

    func cancel() throws {
        guard var state = try load() else { return }
        guard state.phase != "handed-off" else { throw ImportFailure("Use a verified reverse restore after handoff.") }
        if state.phase == "cancelled" { return }
        if InstalledBetaImport.regular(held) {
            try checkFence(state)
            try save(&state, "cancelling")
            try exchange()
            try fm.removeItem(at: held)
            try InstalledBetaImport.sync(work)
        } else {
            try refuse(state.phase != "fenced" && InstalledBetaImport.regular(env), "The original beta environment is unavailable.")
        }
        try save(&state, "cancelled")
    }
}
#endif
