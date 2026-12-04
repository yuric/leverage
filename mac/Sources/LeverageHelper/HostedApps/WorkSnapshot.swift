import Foundation
import LeverageKit

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The work snapshot of a submitted task with Deploy a live app (FR-173,
/// FR-174): a read-only copy of the work folder under
/// `<support folder>/snapshots/<task id>/<hash>`, and its hash.
///
/// The hash is SHA-256 over a canonical archive of the copy, version 1:
///
/// - the bytes `leverage-snapshot-v1` and a NUL;
/// - then one record per entry under the root (the root itself is not an
///   entry), in the order of their relative paths' UTF-8 bytes, compared
///   byte by byte (a shorter prefix first). A relative path joins its
///   components with `/`. Each field ends with a NUL, which no path or
///   link target can contain, so the archive reads back one way only:
///   - a folder: `D`, its path;
///   - a regular file: `F`, its path, `x` when its owner may execute it
///     and `-` otherwise, and the lower-case hex SHA-256 of its bytes;
///   - a symbolic link: `L`, its path, and its target as written (it is
///     never followed).
///
/// Nothing else of a file's mode counts, so the read-only copy and the work
/// folder it came from hash the same; neither do times, owners or extended
/// attributes. Sockets, pipes and devices are not copied, so they are not
/// hashed.
///
/// Some entries are never copied or hashed, at any depth, with everything
/// under them (`isExcluded`): `.git`, `node_modules`, `.env` and every
/// `.env.<anything>`, `.DS_Store` and `.leverage-snapshot`. A work folder's
/// secrets, history and installed packages so never reach a snapshot or an
/// image.
///
/// The work folder is opened once (`OpenFolder`) and read through that
/// descriptor alone: every entry under it is opened relative to its folder
/// and never through a link, so a path changed while it is copied cannot
/// lead the copy elsewhere.
///
/// A work folder with more entries, or more bytes in its files, than
/// `limits` allows is not copied (`tooLarge`): the copy stops as soon as it
/// passes either cap, so a folder that grows while it is copied never fills
/// the support folder. The hosting service refuses an image past the same
/// caps (hosting-api.md, static site caps). A task keeps one snapshot: once
/// the server records a new one, `keepOnly` removes the task's others.
struct WorkSnapshot: Sendable {
    enum Failure: Error, Equatable, Sendable {
        case notAFolder
        case copyFailed
        case tooLarge
    }

    /// The most entries, and the most bytes of regular files, a snapshot
    /// holds, the excluded ones not counted.
    struct Limits: Equatable, Sendable {
        var entries: Int
        var bytes: Int64

        static let standard = Limits(entries: 100_000, bytes: 1 << 30)
    }

    static let archiveVersion = "leverage-snapshot-v1"

    let supportFolder: URL
    var limits: Limits = .standard
    /// Called once a task's folder is opened, before anything is listed or
    /// deleted in it: the tests change the folder's path here. Nil outside
    /// tests.
    var afterOpen: (@Sendable () -> Void)?

    var root: URL { supportFolder.appendingPathComponent("snapshots", isDirectory: true) }

    func folder(taskID: UUID) -> URL {
        root.appendingPathComponent(taskID.contractString, isDirectory: true)
    }

    /// Where the snapshot with this hash of this task is kept.
    func location(taskID: UUID, hash: String) -> URL {
        folder(taskID: taskID).appendingPathComponent(hash, isDirectory: true)
    }

    /// A folder opened once, read through its descriptor (FR-172).
    final class OpenFolder: @unchecked Sendable {
        let descriptor: Int32

        private init(_ descriptor: Int32) { self.descriptor = descriptor }

        deinit { close(descriptor) }

        /// Opens `url`, following any link on its way, as a folder; nil
        /// when it is none.
        static func open(_ url: URL) -> OpenFolder? {
            let descriptor = Darwinish.open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            return descriptor < 0 ? nil : OpenFolder(descriptor)
        }

        /// Opens `url` as a folder that is not itself a link; the folders
        /// on its way may be links.
        static func openNotLink(_ url: URL) -> OpenFolder? {
            let descriptor = Darwinish.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            return descriptor < 0 ? nil : OpenFolder(descriptor)
        }

        /// Whether both descriptors name the same folder.
        func isSame(as other: OpenFolder) -> Bool {
            var mine = stat()
            var theirs = stat()
            guard fstat(descriptor, &mine) == 0, fstat(other.descriptor, &theirs) == 0 else { return false }
            return mine.st_dev == theirs.st_dev && mine.st_ino == theirs.st_ino
        }

        /// The folder `name` in this one, never through a link.
        func child(_ name: String) -> OpenFolder? {
            let opened = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            return opened < 0 ? nil : OpenFolder(opened)
        }

        /// Every name in the folder; nil when it cannot be read.
        func names() -> [String]? {
            var names: [String] = []
            do {
                try forEachName { names.append($0) }
            } catch {
                return nil
            }
            return names
        }

        /// Whether `name` here is a folder, not a link to one.
        func isFolder(_ name: String) -> Bool {
            var info = stat()
            return fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFDIR
        }

        /// Removes the entry `name` of this folder with all in it. A link
        /// or a file is unlinked. A folder is opened without following a
        /// link, given write permission back through that descriptor, and
        /// emptied through it, so nothing is listed, changed or removed
        /// anywhere a path swapped meanwhile might lead.
        func removeEntry(_ name: String) {
            guard WorkSnapshot.isEntryName(name) else { return }
            guard isFolder(name), let inner = child(name) else {
                // Not a folder, or no longer one: unlinking never follows.
                unlinkat(descriptor, name, 0)
                return
            }
            fchmod(inner.descriptor, 0o700)
            for entry in inner.names() ?? [] { inner.removeEntry(entry) }
            unlinkat(descriptor, name, AT_REMOVEDIR)
        }

        /// Gives each name in the folder but `.` and `..` to `body` as it
        /// is read, none kept; a failed read is `copyFailed`, never an end.
        func forEachName(_ body: (String) throws(Failure) -> Void) throws(Failure) {
            let copy = dup(descriptor)
            guard copy >= 0 else { throw .copyFailed }
            guard let stream = fdopendir(copy) else {
                close(copy)
                throw .copyFailed
            }
            defer { closedir(stream) }
            rewinddir(stream)
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw .copyFailed }
                    return
                }
                let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                    String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                }
                if name != "." && name != ".." { try body(name) }
            }
        }
    }

    /// Copies the work folder at `work` into a read-only snapshot, as
    /// `take(folder:taskID:)` does; `work` may be reached through links.
    func take(work: URL, taskID: UUID) throws(Failure) -> (hash: String, path: URL, fresh: Bool) {
        guard let folder = OpenFolder.open(work) else { throw .notAFolder }
        return try take(folder: folder, taskID: taskID)
    }

    /// Copies the opened work folder into a read-only snapshot and answers
    /// its hash and path. A snapshot of the same bytes already taken for
    /// the task is kept and answered again (`fresh` false). No other
    /// snapshot of the task is touched: `keepOnly` removes them once the
    /// server records this one.
    func take(folder source: OpenFolder, taskID: UUID) throws(Failure) -> (hash: String, path: URL, fresh: Bool) {
        let manager = FileManager.default
        let taskFolder = folder(taskID: taskID)
        let stagingName = ".taking-\(UUID().uuidString.lowercased())"
        let staging = taskFolder.appendingPathComponent(stagingName, isDirectory: true)
        do {
            try manager.createDirectory(
                at: taskFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw .copyFailed
        }
        // Never through a link put where the task's folder goes: what is
        // removed and renamed below is named in the folder opened here.
        guard case .real(let held) = self.taskFolder(taskID: taskID) else { throw .copyFailed }
        do {
            try Self.copyTree(from: source, to: staging, limits: limits)
            try Self.makeReadOnly(staging)
        } catch {
            held.remove(stagingName)
            throw error as? Failure == .tooLarge ? .tooLarge : .copyFailed
        }
        let hash: String
        do {
            hash = try Self.hash(staging)
        } catch {
            held.remove(stagingName)
            throw .copyFailed
        }
        let final = location(taskID: taskID, hash: hash)
        if held.isFolder(hash), (try? Self.hash(final)) == hash {
            held.remove(stagingName)
            return (hash, final, false)
        }
        held.remove(hash)
        guard held.rename(stagingName, to: hash) else {
            held.remove(stagingName)
            throw .copyFailed
        }
        return (hash, final, true)
    }

    /// What is at the task's place under the snapshot root. Links are
    /// never followed there: a root or a task folder that is a link, or
    /// anything but a folder, is `unsafe`, and nothing is listed, made or
    /// deleted through it.
    enum TaskFolder {
        /// Nothing there: the task has no snapshot.
        case absent
        /// A real folder directly in the real snapshot root, held open.
        case real(HeldFolder)
        /// Not a folder of ours, or one that could not be opened.
        case unsafe

        var isUnsafe: Bool {
            if case .unsafe = self { return true }
            return false
        }
    }

    /// A task's snapshot folder and the snapshot root, both opened without
    /// following a link and kept open. Everything listed, removed or
    /// renamed in the task's folder is named relative to these descriptors
    /// (`openat`, `unlinkat`, `renameat`), so a path changed after the
    /// folder was opened leads nowhere else: the one place every snapshot
    /// list and removal goes through.
    final class HeldFolder: Sendable {
        let root: OpenFolder
        let folder: OpenFolder
        let name: String

        fileprivate init(root: OpenFolder, folder: OpenFolder, name: String) {
            self.root = root
            self.folder = folder
            self.name = name
        }

        /// The names in the folder, sorted; nil when it cannot be read.
        func names() -> [String]? { folder.names()?.sorted() }

        /// Whether `name` is a folder here, not a link to one.
        func isFolder(_ name: String) -> Bool { folder.isFolder(name) }

        /// Removes the entry `name` with all in it, never through a link.
        func remove(_ name: String) { folder.removeEntry(name) }

        func rename(_ name: String, to other: String) -> Bool {
            renameat(folder.descriptor, name, folder.descriptor, other) == 0
        }

        /// Removes the task's folder itself from the root when it is empty.
        func removeIfEmpty() { unlinkat(root.descriptor, name, AT_REMOVEDIR) }
    }

    /// Opens the task's folder for listing and removal: the root, not a
    /// link, then the folder in it, not a link.
    func taskFolder(taskID: UUID) -> TaskFolder {
        errno = 0
        guard let rootFolder = OpenFolder.openNotLink(root) else { return errno == ENOENT ? .absent : .unsafe }
        let name = taskID.contractString
        errno = 0
        guard let folder = rootFolder.child(name) else { return errno == ENOENT ? .absent : .unsafe }
        afterOpen?()
        return .real(HeldFolder(root: rootFolder, folder: folder, name: name))
    }

    /// Where the snapshot with this hash is when it is a real folder in
    /// the task's real folder; nil otherwise, as for one that is missing.
    func realLocation(taskID: UUID, hash: String) -> URL? {
        guard case .real(let held) = taskFolder(taskID: taskID), held.isFolder(hash) else { return nil }
        return location(taskID: taskID, hash: hash)
    }

    /// The names in the task's snapshot folder: each snapshot's hash, and
    /// any half-made copy. Empty when the task has no folder; nil when
    /// what is there is not a folder of ours or could not be read, so
    /// that a caller never takes "not read" for "nothing there".
    func names(taskID: UUID) -> [String]? {
        switch taskFolder(taskID: taskID) {
        case .absent: return []
        case .unsafe: return nil
        case .real(let held): return held.names()
        }
    }

    /// Removes the named entries of the task's snapshot folder and no
    /// other, then the folder itself once it is empty. Answers the names
    /// still there, read from the folder afterwards: all of them when it
    /// is not a folder of ours or cannot be read, since nothing is then
    /// deleted or known to be gone. A snapshot or copy made after the
    /// names were listed stays.
    func remove(names: [String], taskID: UUID) -> [String] {
        switch taskFolder(taskID: taskID) {
        case .absent: return []
        case .unsafe: return names
        case .real(let held):
            for name in names where Self.isEntryName(name) { held.remove(name) }
            guard let rest = held.names() else { return names }
            if rest.isEmpty { held.removeIfEmpty() }
            return names.filter(rest.contains)
        }
    }

    /// A name of one entry of a folder: no path, and not the folder or its parent.
    static func isEntryName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && name != "." && name != ".."
    }

    /// Removes the task's snapshots but the one with `hash`, the one the
    /// server recorded. A copy another take is still making (`.taking-`)
    /// is left to that take.
    func keepOnly(taskID: UUID, hash: String) {
        guard case .real(let held) = taskFolder(taskID: taskID), let names = held.names() else { return }
        for name in names where name != hash && !name.hasPrefix(".taking-") { held.remove(name) }
    }

    // MARK: - The hash

    /// The canonical archive's SHA-256, in lower-case hex.
    static func hash(_ folder: URL) throws -> String {
        var hasher = SHA256Hasher()
        hasher.update(Data(archiveVersion.utf8 + [0]))
        for entry in try entries(folder) {
            switch entry.kind {
            case .folder:
                hasher.update(record(["D", entry.path]))
            case .file(let executable):
                let content = try fileHash(folder.appendingPathComponent(entry.path))
                hasher.update(record(["F", entry.path, executable ? "x" : "-", content]))
            case .link(let target):
                hasher.update(record(["L", entry.path, target]))
            }
        }
        return hasher.finalizeHex()
    }

    private static func record(_ fields: [String]) -> Data {
        var data = Data()
        for field in fields {
            data.append(contentsOf: field.utf8)
            data.append(0)
        }
        return data
    }

    struct Entry: Equatable {
        enum Kind: Equatable {
            case folder
            case file(executable: Bool)
            case link(target: String)
        }

        let path: String
        let kind: Kind
    }

    /// Whether an entry with this name is left out of every snapshot and its
    /// hash, with everything under it.
    static func isExcluded(name: String) -> Bool {
        excludedNames.contains(name) || name.hasPrefix(".env.")
    }

    static let excludedNames: Set<String> = [".git", "node_modules", ".env", ".DS_Store", ".leverage-snapshot"]

    /// Every entry under `folder`, sorted by the UTF-8 bytes of its path,
    /// without the excluded ones unless `all`.
    static func entries(_ folder: URL, all: Bool = false) throws -> [Entry] {
        var found: [Entry] = []
        func walk(_ relative: String) throws {
            let absolute = relative.isEmpty ? folder.path : folder.path + "/" + relative
            for name in try FileManager.default.contentsOfDirectory(atPath: absolute) {
                if !all && isExcluded(name: name) { continue }
                let path = relative.isEmpty ? name : relative + "/" + name
                let full = folder.path + "/" + path
                var info = stat()
                guard lstat(full, &info) == 0 else { throw Failure.copyFailed }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    found.append(Entry(path: path, kind: .folder))
                    try walk(path)
                case S_IFREG:
                    found.append(Entry(path: path, kind: .file(executable: info.st_mode & S_IXUSR != 0)))
                case S_IFLNK:
                    let target = try FileManager.default.destinationOfSymbolicLink(atPath: full)
                    found.append(Entry(path: path, kind: .link(target: target)))
                default:
                    continue
                }
            }
        }
        try walk("")
        return found.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
    }

    private static func fileHash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256Hasher()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(chunk)
        }
        return hasher.finalizeHex()
    }

    // MARK: - The copy

    /// Copies the opened tree entry by entry into `destination`, which it
    /// makes: folders made, files copied byte by byte, links made again
    /// with their targets as written, anything else and the excluded names
    /// left out. Each entry is opened relative to its folder's descriptor
    /// and never through a link. Names are read one at a time, and the
    /// copy throws `tooLarge` as soon as it passes `limits`, the excluded
    /// entries not counted; the names it leaves out are bounded by the same
    /// entry cap, so a folder of countless left-out names ends too.
    static func copyTree(from source: OpenFolder, to destination: URL, limits: Limits) throws(Failure) {
        try TreeCopy(limits: limits).folder(source, to: destination.path)
    }

    private final class TreeCopy {
        let limits: Limits
        var entries = 0
        var leftOut = 0
        var bytes: Int64 = 0

        init(limits: Limits) { self.limits = limits }

        func folder(_ source: OpenFolder, to destination: String) throws(Failure) {
            guard mkdir(destination, 0o700) == 0 else { throw .copyFailed }
            try source.forEachName { (name: String) throws(Failure) in
                try entry(name, in: source, to: destination)
            }
        }

        private func entry(_ name: String, in source: OpenFolder, to destination: String) throws(Failure) {
            if WorkSnapshot.isExcluded(name: name) { return try leaveOut() }
            var info = stat()
            guard fstatat(source.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw .copyFailed }
            let target = destination + "/" + name
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                try count()
                guard let child = source.child(name) else { throw .copyFailed }
                try folder(child, to: target)
            case S_IFREG:
                try count()
                try file(name, in: source, to: target)
            case S_IFLNK:
                try count()
                try link(name, in: source, to: target)
            default:
                try leaveOut()
            }
        }

        private func leaveOut() throws(Failure) {
            leftOut += 1
            if leftOut > limits.entries { throw .tooLarge }
        }

        private func count() throws(Failure) {
            entries += 1
            if entries > limits.entries { throw .tooLarge }
        }

        private func file(_ name: String, in source: OpenFolder, to target: String) throws(Failure) {
            // Non-blocking, so a pipe put in the file's place cannot stall
            // the copy; it is then refused as no regular file.
            let input = openat(source.descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard input >= 0 else { throw .copyFailed }
            defer { close(input) }
            var info = stat()
            guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw .copyFailed }
            let mode: mode_t = info.st_mode & S_IXUSR != 0 ? 0o700 : 0o600
            let output = Darwinish.open(target, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
            guard output >= 0 else { throw .copyFailed }
            defer { close(output) }
            let size = 1 << 20
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
            defer { buffer.deallocate() }
            while true {
                let read = Darwinish.read(input, buffer, size)
                if read == 0 { break }
                guard read > 0 else { throw .copyFailed }
                bytes += Int64(read)
                if bytes > limits.bytes { throw .tooLarge }
                var written = 0
                while written < read {
                    let wrote = Darwinish.write(output, buffer + written, read - written)
                    guard wrote > 0 else { throw .copyFailed }
                    written += wrote
                }
            }
        }

        private func link(_ name: String, in source: OpenFolder, to target: String) throws(Failure) {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let length = readlinkat(source.descriptor, name, &buffer, buffer.count - 1)
            guard length >= 0 else { throw .copyFailed }
            let destination = String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard symlink(destination, target) == 0 else { throw .copyFailed }
        }
    }

    /// Takes every write permission away, files first, then folders from
    /// the deepest up, then the root.
    static func makeReadOnly(_ folder: URL) throws {
        let manager = FileManager.default
        let all = try entries(folder, all: true)
        for entry in all {
            if case .file(let executable) = entry.kind {
                try manager.setAttributes(
                    [.posixPermissions: executable ? 0o500 : 0o400],
                    ofItemAtPath: folder.appendingPathComponent(entry.path).path)
            }
        }
        for entry in all.reversed() where entry.kind == .folder {
            try manager.setAttributes(
                [.posixPermissions: 0o500], ofItemAtPath: folder.appendingPathComponent(entry.path).path)
        }
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    }

    /// Removes the entry at `url` with all in it: its folder is opened,
    /// following links on the way to it, and the entry removed in it,
    /// never through a link.
    static func remove(_ url: URL) {
        OpenFolder.open(url.deletingLastPathComponent())?.removeEntry(url.lastPathComponent)
    }

    static func isFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

/// The C library's `open`, `read` and `write`, named apart from the methods
/// above that share their names.
private enum Darwinish {
    static func open(_ path: String, _ flags: Int32, _ mode: mode_t = 0) -> Int32 {
        #if canImport(Darwin)
        Darwin.open(path, flags, mode)
        #else
        Glibc.open(path, flags, mode)
        #endif
    }

    static func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.read(descriptor, buffer, count)
        #else
        Glibc.read(descriptor, buffer, count)
        #endif
    }

    static func write(_ descriptor: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.write(descriptor, buffer, count)
        #else
        Glibc.write(descriptor, buffer, count)
        #endif
    }
}
