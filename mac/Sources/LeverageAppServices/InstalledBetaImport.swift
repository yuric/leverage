#if LEVERAGE_NATIVE_CANDIDATE && os(macOS)
import CryptoKit
import Darwin
import Foundation

struct ImportFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// A Docker beta workspace chosen for import into the native runtime. The
/// app fences and exports the beta (InstalledBetaJournal); the native
/// runtime restores it through bin/restore's runtime handoff. Only `input`
/// and `reply` pass between them. The beta's passwords and checkpoint stay
/// in its own support folder.
struct InstalledBetaImport: Sendable {
    static let directoryName = "runtime-import"
    let source: URL
    let directory: URL
    var input: URL { directory.appendingPathComponent("input") }
    var reply: URL { directory.appendingPathComponent("reply") }
    var work: URL { source.appendingPathComponent("runtime-cutover") }
    var enabledProof: URL { input.appendingPathComponent("handed-off.json") }

    /// Records the choice before the runtime first creates `workspace`.
    static func select(source rawSource: URL, support: URL, workspace: URL) throws -> Self {
        let source = try physical(rawSource)
        let fm = FileManager.default
        guard regular(source.appendingPathComponent("server/compose.yaml")),
              !fm.fileExists(atPath: workspace.path) else {
            throw ImportFailure("Choose a beta workspace before this Mac starts a new workspace.")
        }
        let directory = support.appendingPathComponent(directoryName)
        let temporary = support.appendingPathComponent("select-" + UUID().uuidString)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temporary) }
        let draft = Self(source: source, directory: temporary)
        for url in [draft.input, draft.reply] {
            try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try save(Data(source.path.utf8), to: temporary.appendingPathComponent("source"))
        guard renamex_np(temporary.path, directory.path, UInt32(RENAME_EXCL)) == 0 else { throw POSIXError(.EEXIST) }
        try sync(support)
        return Self(source: source, directory: directory)
    }

    static func existing(support: URL) throws -> Self? {
        let directory = support.appendingPathComponent(directoryName)
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        guard folder(directory), folder(directory.appendingPathComponent("input")), folder(directory.appendingPathComponent("reply")),
              regular(directory.appendingPathComponent("source")) else { throw ImportFailure("The selected workspace record is incomplete.") }
        let path = try String(contentsOf: directory.appendingPathComponent("source"), encoding: .utf8)
        guard path.hasPrefix("/") else { throw ImportFailure("The selected workspace record is incomplete.") }
        return Self(source: URL(fileURLWithPath: path, isDirectory: true), directory: directory)
    }

    /// The beta app's own lock: the beta cannot open while it is held.
    func lockSource() throws -> AppLock {
        guard Self.folder(source), Self.folder(source.appendingPathComponent("server")) else {
            throw ImportFailure("The selected beta workspace is unavailable.")
        }
        return try AppLock(supportFolder: source, requireRegularFile: true)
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
            guard proof.phase == "handed-off", let generation = proof.generation else {
                throw ImportFailure("The beta workspace has no completed export.")
            }
            try InstalledBetaHostFiles(self, generation: generation).install()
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
            This Leverage workspace moved to Leverage Native Candidate. The beta app no longer opens it.
            Its database volume, backups and the parked settings in runtime-cutover are kept for recovery.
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
