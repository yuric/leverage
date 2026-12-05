#if LEVERAGE_PUBLIC_RELEASE && os(macOS)
import CryptoKit
import Darwin
import Foundation

struct ImportFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// The Docker beta's workspace, moved into the native runtime in place. The
/// public app and the beta share one support folder, and the app's own
/// AppLock already keeps the beta app closed. The app fences and exports
/// the beta (InstalledBetaJournal); the native runtime restores it through
/// bin/restore's runtime handoff. Only `input` and `reply` pass between
/// them. Logins' settings (`accounts`) and review snapshots (`snapshots`)
/// are already where the native workspace reads them.
struct InstalledBetaImport: Sendable {
    static let directoryName = "runtime-import"
    /// Written by runtime.rb in the workspace once it holds data.
    static let populatedMarker = "populated"
    static let declinedMarker = "beta-import-declined"
    /// The shared support folder: the beta's source and the import's home.
    let source: URL
    var directory: URL { source.appendingPathComponent(Self.directoryName) }
    var input: URL { directory.appendingPathComponent("input") }
    var reply: URL { directory.appendingPathComponent("reply") }
    var work: URL { source.appendingPathComponent("runtime-cutover") }
    var enabledProof: URL { input.appendingPathComponent("handed-off.json") }
    /// runtime.rb's database profile. It publishes it only after it found the
    /// native workspace's database without a workspace or an event and cleared
    /// it for this import, so it is also what lets an abandoned import take
    /// `native/` with it (finishParking).
    var profile: URL { reply.appendingPathComponent("target.json") }

    init(support: URL) { source = support }

    /// Offered while the beta's Compose workspace is still in place (its
    /// `.env` not yet fenced) and nothing marks the native workspace as
    /// having data. The app cannot read that database, and builds before this
    /// one never wrote the marker: the runtime checks the database before
    /// anything is exported, refuses to import over data and marks it.
    static func offerable(support: URL, workspace: URL) -> Bool {
        regular(support.appendingPathComponent("server/compose.yaml")) && regular(support.appendingPathComponent("server/.env"))
            && !FileManager.default.fileExists(atPath: workspace.appendingPathComponent(populatedMarker).path)
            && !FileManager.default.fileExists(atPath: support.appendingPathComponent(declinedMarker).path)
            && !FileManager.default.fileExists(atPath: support.appendingPathComponent(directoryName).path)
    }

    /// The owner chose a new workspace; the beta is not offered again.
    static func decline(support: URL) throws {
        try save(Data(), to: support.appendingPathComponent(declinedMarker))
    }

    static func select(support rawSupport: URL) throws -> Self {
        let support = try physical(rawSupport)
        let fm = FileManager.default
        let temporary = support.appendingPathComponent("select-" + UUID().uuidString)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temporary) }
        for name in ["input", "reply"] {
            try fm.createDirectory(at: temporary.appendingPathComponent(name), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        guard renamex_np(temporary.path, support.appendingPathComponent(directoryName).path, UInt32(RENAME_EXCL)) == 0 else { throw POSIXError(.EEXIST) }
        try sync(support)
        return Self(support: support)
    }

    static func existing(support rawSupport: URL) throws -> Self? {
        let directory = rawSupport.appendingPathComponent(directoryName)
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        guard folder(directory), folder(directory.appendingPathComponent("input")), folder(directory.appendingPathComponent("reply")) else {
            throw ImportFailure("The beta import record is incomplete.")
        }
        return Self(support: try physical(rawSupport))
    }

    /// With an archive, gives the runtime the frozen dump and its fenced
    /// checkpoint. Without one, the checkpoint must record the handoff.
    func publish(_ state: Data, archive: URL?) throws {
        if let archive {
            // A copy (an APFS clone) has its own permissions. The original dump stays private.
            let temporary = input.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try FileManager.default.copyItem(at: archive, to: temporary)
            guard chmod(temporary.path, 0o400) == 0 else { throw POSIXError(.EACCES) }
            try Self.sync(temporary)
            guard rename(temporary.path, input.appendingPathComponent("source.dump").path) == 0 else { throw POSIXError(.EIO) }
            try Self.save(state, to: input.appendingPathComponent("fenced.json"), mode: 0o400)
        } else {
            let proof = try JSONDecoder().decode(ImportCheckpoint.self, from: state)
            guard proof.phase == "handed-off" else { throw ImportFailure("The beta workspace has no completed export.") }
            try markMoved()
            try Self.save(state, to: enabledProof, mode: 0o400)
        }
    }

    static let movedNotice = "MOVED-TO-NATIVE.txt"

    /// Beside the fenced `server/.env`: the beta app cannot say why its
    /// database has no password, so the folder says it.
    private func markMoved() throws {
        let notice = source.appendingPathComponent("server").appendingPathComponent(Self.movedNotice)
        guard !Self.regular(notice) else { return }
        try Self.save(Data("""
            This Leverage workspace moved into the Leverage app's native workspace (../native).
            The beta app no longer opens it. Its database volume, backups and the parked settings
            in ../runtime-cutover are kept for recovery.
            Do not give the database a new password or put a new .env here: that would reopen an
            outdated copy beside the moved workspace. To go back, see "Preparing an installed beta
            workspace for a candidate runtime" in docs/DEPLOY.md.

            """.utf8), to: notice, mode: 0o444)
    }

    /// Docker's Compose labels and the installed operator journal use
    /// realpath(3). Foundation can spell /private/var as /var on macOS.
    static func physical(_ url: URL) throws -> URL {
        guard let path = realpath(url.path, nil) else { throw POSIXError(.ENOENT) }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }

    static func regular(_ url: URL) -> Bool { type(url, S_IFREG) }
    static func folder(_ url: URL) -> Bool { type(url, S_IFDIR) }
    private static func type(_ url: URL, _ expected: mode_t) -> Bool {
        var statbuf = stat()
        return lstat(url.path, &statbuf) == 0 && statbuf.st_mode & S_IFMT == expected
    }

    static func sync(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw POSIXError(.EIO) }
    }

    static func save(_ data: Data, to file: URL, mode: mode_t = 0o600) throws {
        let parent = file.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        guard chmod(temporary.path, mode) == 0 else { throw POSIXError(.EACCES) }
        try sync(temporary)
        guard rename(temporary.path, file.path) == 0 else { throw POSIXError(.EIO) }
        try sync(parent)
    }

    static func digest(_ url: URL) throws -> String {
        guard regular(url) else { throw ImportFailure("A required migration file is unavailable.") }
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        var hash = SHA256()
        while let data = try stream.read(upToCount: 1024 * 1024), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
#endif
