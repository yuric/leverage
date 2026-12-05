#if LEVERAGE_NATIVE_CANDIDATE && os(macOS)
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
    func preflight(schema: String) throws
    func freeze(to archive: URL) throws -> [ImportWatermark]
    func stageHostFiles(_ selection: InstalledBetaImport, generation: String, expected: [ImportWatermark]) throws
    func retire(expected: [ImportWatermark]) throws
    func checkRetired() throws
}

/// Compatible with scripts/beta_runtime_cutover.py and bin/restore. The
/// caller owns the source's AppLock for the entire operation.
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
            try refuse(try fm.contentsOfDirectory(atPath: work.path).isEmpty, "The source checkpoint is incomplete.")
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
                   && !target.system_identifier.isEmpty && target.system_identifier.allSatisfy(\.isNumber)
                   && target.database == "leverage_production" && !target.build.isEmpty,
                   "The candidate returned an invalid database profile.")
        var state = try load()
        try refuse(state?.phase != "cancelling", "Finish restoring the original beta before importing again.")
        if !InstalledBetaImport.regular(held) {
            try refuse(!fm.fileExists(atPath: held.path) && state?.phase != "handed-off" && state?.phase != "fenced",
                       "The source's durable fence is missing.")
            try backend.preflight(schema: target.schema)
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
            fresh.workspaces = try backend.freeze(to: partial)
            try refuse(fresh.workspaces?.isEmpty == false, "No populated source workspace was found.")
            try InstalledBetaImport.sync(partial)
            fresh.sha256 = try InstalledBetaImport.digest(partial)
            let generation = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
            fresh.generation = generation
            try backend.stageHostFiles(selection, generation: generation, expected: fresh.workspaces ?? [])
            guard rename(partial.path, archive.path) == 0 else { throw POSIXError(.EIO) }
            try save(&fresh, "exported")
            try fm.createDirectory(at: held, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try exchange()
            state = fresh
        }
        guard var frozen = state, let marks = frozen.workspaces else { throw ImportFailure("The fenced export is incomplete.") }
        try refuse(frozen.target == target, "This source was prepared for another destination.")
        try checkFence(frozen)
        try refuse(try InstalledBetaImport.digest(archive) == frozen.sha256, "The final beta archive changed.")
        if frozen.phase == "exported" {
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
            guard let generation = state.generation else { throw ImportFailure("The export generation is missing.") }
            try InstalledBetaHostFiles(selection, generation: generation).verifyBeforeHandoff()
            state.destination = receipt
            try save(&state, "handed-off")
        }
        return state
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
