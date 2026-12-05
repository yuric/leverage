#if LEVERAGE_NATIVE_CANDIDATE && os(macOS)
import Darwin
import Foundation

struct BetaLogin: Codable { let id, workspace_id: UUID }
/// A review snapshot that a live-app build still needs (WorkSnapshot's layout).
struct BetaSnapshot: Codable, Equatable { let task_id: UUID; let snapshot_hash: String }

/// Mac files the frozen database refers to, copied from the beta's support
/// folder: each login's provider settings, and the review snapshots of live
/// apps not yet built. The helper checks a snapshot's hash before it builds.
/// The runtime never reads them. Keep this generation beside the import; an
/// abandoned import parks it with the rest.
struct InstalledBetaHostFiles {
    let selection: InstalledBetaImport
    let generation: String
    private let fm = FileManager.default
    private var stage: URL { selection.directory.appendingPathComponent("host-" + generation) }
    private var marker: String { ".leverage-import-generation" }
    private static let slots = ["accounts", "snapshots"]
    init(_ selection: InstalledBetaImport, generation: String) { self.selection = selection; self.generation = generation }

    func stage(logins: [BetaLogin], snapshots: [BetaSnapshot] = []) throws {
        guard ImportDestination.isDigest(generation) else { throw ImportFailure("The export generation changed.") }
        let temp = selection.directory.appendingPathComponent("prepare-host-" + UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        let accounts = selection.source.appendingPathComponent("accounts")
        if try Self.exists(accounts) {
            guard InstalledBetaImport.folder(accounts) else { throw ImportFailure("The beta account settings directory changed.") }
            let target = temp.appendingPathComponent("accounts")
            for login in logins {
                let name = login.id.uuidString.lowercased(), source = accounts.appendingPathComponent(login.id.uuidString.lowercased())
                guard try Self.exists(source) else { continue }
                try fm.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let dest = target.appendingPathComponent(name)
                try PrivateFolderCopy.copy(source, to: dest, confined: true)
                let mark = dest.appendingPathComponent(".leverage-workspace")
                if try Self.exists(mark) {
                    guard InstalledBetaImport.regular(mark),
                          UUID(uuidString: try String(contentsOf: mark, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) == login.workspace_id else {
                        throw ImportFailure("A beta login's settings belong to another workspace.")
                    }
                }
            }
        }
        for snapshot in snapshots {
            let task = snapshot.task_id.uuidString.lowercased()
            guard ImportDestination.isDigest(snapshot.snapshot_hash) else { throw ImportFailure("A reviewed live app has an invalid snapshot name.") }
            let source = selection.source.appendingPathComponent("snapshots/\(task)/\(snapshot.snapshot_hash)")
            guard InstalledBetaImport.folder(source) else {
                throw ImportFailure("The reviewed files of a live app waiting to be built are missing from the beta. Finish or cancel that deploy in the beta, then try again.")
            }
            let folder = temp.appendingPathComponent("snapshots/" + task)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // A snapshot keeps its links as they were; the hash covers their targets.
            try PrivateFolderCopy.copy(source, to: folder.appendingPathComponent(snapshot.snapshot_hash), confined: false)
            try InstalledBetaImport.sync(folder)
        }
        if InstalledBetaImport.folder(temp.appendingPathComponent("snapshots")) {
            try InstalledBetaImport.sync(temp.appendingPathComponent("snapshots"))
        }
        let slots = Self.slots.filter { InstalledBetaImport.folder(temp.appendingPathComponent($0)) }
        try InstalledBetaImport.save(JSONEncoder().encode(slots), to: temp.appendingPathComponent("directories.json"))
        for name in slots {
            // The copies have already flushed their files and directories.
            try InstalledBetaImport.save(Data(generation.utf8), to: temp.appendingPathComponent(name).appendingPathComponent(marker))
            let dest = selection.directory.deletingLastPathComponent().appendingPathComponent(name)
            guard try !Self.exists(dest) else { throw ImportFailure("This Mac already has local workspace files. Its files were kept.") }
        }
        try InstalledBetaImport.sync(temp)
        guard renamex_np(temp.path, stage.path, UInt32(RENAME_EXCL)) == 0 else { throw POSIXError(.EEXIST) }
        try InstalledBetaImport.sync(selection.directory)
    }

    private func inventory() throws -> [String] {
        guard ImportDestination.isDigest(generation), InstalledBetaImport.folder(stage) else {
            throw ImportFailure("The private beta settings export is missing. Keep both workspaces for recovery.")
        }
        let index = stage.appendingPathComponent("directories.json")
        guard InstalledBetaImport.regular(index) else { throw ImportFailure("The saved Mac settings inventory is missing.") }
        let slots = try JSONDecoder().decode([String].self, from: Data(contentsOf: index))
        guard slots == Self.slots.filter({ slots.contains($0) }) else { throw ImportFailure("The saved Mac settings inventory changed.") }
        return slots
    }

    func verifyBeforeHandoff() throws {
        let support = selection.directory.deletingLastPathComponent()
        for name in try inventory() {
            guard try marked(stage.appendingPathComponent(name)), try !Self.exists(support.appendingPathComponent(name)) else {
                throw ImportFailure("The staged Mac settings changed. Keep both workspaces for recovery.")
            }
        }
    }

    /// A rename keeps the generation mark inside each directory. A retry
    /// can identify an already-published directory before the helper starts.
    func install() throws {
        let support = selection.directory.deletingLastPathComponent()
        for name in try inventory() {
            let source = stage.appendingPathComponent(name), dest = support.appendingPathComponent(name)
            if try Self.exists(source) {
                guard try marked(source), renamex_np(source.path, dest.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw ImportFailure("The candidate's existing workspace files were kept. Its settings could not be installed.")
                }
                try InstalledBetaImport.sync(stage)
                try InstalledBetaImport.sync(support)
            } else {
                guard try Self.exists(dest), try marked(dest) else { throw ImportFailure("The verified Mac settings directory is missing or belongs to another export.") }
            }
        }
    }

    private func marked(_ dir: URL) throws -> Bool {
        let file = dir.appendingPathComponent(marker)
        return try InstalledBetaImport.folder(dir) && InstalledBetaImport.regular(file) && String(contentsOf: file, encoding: .utf8) == generation
    }

    private static func exists(_ path: URL) throws -> Bool {
        var info = stat()
        if lstat(path.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw POSIXError(.EACCES)
    }
}

private enum PrivateFolderCopy {
    private static let directoryFlags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW
    private static func failed() -> ImportFailure { ImportFailure("A file in the beta's support folder changed while it was copied, or a login setting points outside its folder. The beta's files were kept.") }

    /// `confined` refuses links that leave the copied folder.
    static func copy(_ source: URL, to target: URL, confined: Bool) throws {
        let root = open(source.path, directoryFlags)
        guard root >= 0 else { throw failed() }
        defer { close(root) }
        var links = [URL]()
        try directory(root, target: target, depth: 0, links: &links, confined: confined)
        let base = try InstalledBetaImport.physical(target).path
        for link in links {
            guard let resolved = try? InstalledBetaImport.physical(link).path,
                  resolved == base || resolved.hasPrefix(base + "/") else { throw failed() }
        }
    }

    private static func directory(_ fd: Int32, target: URL, depth: Int, links: inout [URL], confined: Bool) throws {
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_uid == getuid(), mkdir(target.path, 0o700) == 0 else { throw failed() }
        let copy = dup(fd)
        guard copy >= 0 else { throw failed() }
        guard let stream = fdopendir(copy) else { close(copy); throw failed() }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else { if errno != 0 { throw failed() }; break }
            guard let name = withUnsafePointer(to: &entry.pointee.d_name, { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(validatingCString: $0) }
            }) else { throw failed() }
            if name == "." || name == ".." { continue }
            let dest = target.appendingPathComponent(name)
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_uid == getuid() else { throw failed() }
            if info.st_mode & S_IFMT == S_IFLNK {
                var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
                let count = readlinkat(fd, name, &bytes, bytes.count)
                guard count > 0, count < bytes.count, let path = String(bytes: bytes[..<count], encoding: .utf8) else { throw failed() }
                if confined {
                    guard !path.hasPrefix("/") else { throw failed() }
                    var inside = depth
                    for component in path.split(separator: "/") where component != "." {
                        inside += component == ".." ? -1 : 1
                        guard inside >= 0 else { throw failed() }
                    }
                }
                guard symlink(path, dest.path) == 0 else { throw failed() }
                if confined { links.append(dest) }
                continue
            }
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFDIR || kind == S_IFREG else { throw failed() }
            let input = openat(fd, name, kind == S_IFDIR ? directoryFlags : O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard input >= 0 else { throw failed() }
            defer { close(input) }
            var initial = stat(), final = stat()
            guard fstat(input, &initial) == 0, initial.st_dev == info.st_dev, initial.st_ino == info.st_ino, initial.st_mode == info.st_mode else { throw failed() }
            if kind == S_IFDIR { try directory(input, target: dest, depth: depth + 1, links: &links, confined: confined); continue }
            guard info.st_nlink == 1 else { throw failed() }
            let out = open(dest.path, O_WRONLY | O_CLOEXEC | O_CREAT | O_EXCL, 0o600 | (info.st_mode & 0o100))
            guard out >= 0 else { throw failed() }
            defer { close(out) }
            guard fcopyfile(input, out, nil, copyfile_flags_t(COPYFILE_DATA)) == 0, fsync(out) == 0,
                  fstat(input, &final) == 0, unchanged(initial, final) else { throw failed() }
        }
        guard fstat(fd, &after) == 0, unchanged(before, after) else { throw failed() }
        try InstalledBetaImport.sync(target)
    }

    private static func unchanged(_ a: stat, _ b: stat) -> Bool {
        a.st_size == b.st_size && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }
}
#endif
