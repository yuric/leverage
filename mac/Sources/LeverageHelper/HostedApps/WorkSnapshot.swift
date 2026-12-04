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
        let staging = taskFolder.appendingPathComponent(".taking-\(UUID().uuidString.lowercased())", isDirectory: true)
        do {
            try manager.createDirectory(
                at: taskFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // Never through a link put where the task's folder goes.
            guard case .real = self.taskFolder(taskID: taskID) else { throw Failure.copyFailed }
            try Self.copyTree(from: source, to: staging, limits: limits)
            try Self.makeReadOnly(staging)
        } catch {
            Self.remove(staging)
            throw error as? Failure == .tooLarge ? .tooLarge : .copyFailed
        }
        let hash: String
        do {
            hash = try Self.hash(staging)
        } catch {
            Self.remove(staging)
            throw .copyFailed
        }
        let final = location(taskID: taskID, hash: hash)
        if Self.isFolder(final), (try? Self.hash(final)) == hash {
            Self.remove(staging)
            return (hash, final, false)
        }
        Self.remove(final)
        do {
            try manager.moveItem(at: staging, to: final)
        } catch {
            Self.remove(staging)
            throw .copyFailed
        }
        return (hash, final, true)
    }

    /// What is at the task's place under the snapshot root. Links are
    /// never followed there: a root or a task folder that is a link, or
    /// anything but a folder, or that resolves outside the root, is
    /// `unsafe`, and nothing is listed, made or deleted through it.
    enum TaskFolder: Equatable {
        /// Nothing there: the task has no snapshot.
        case absent
        /// A real folder directly under the real snapshot root.
        case real(URL)
        /// Not a folder of ours, or one that could not be looked at.
        case unsafe
    }

    func taskFolder(taskID: UUID) -> TaskFolder {
        let folder = folder(taskID: taskID)
        for path in [root.path, folder.path] {
            var info = stat()
            guard lstat(path, &info) == 0 else { return errno == ENOENT ? .absent : .unsafe }
            guard info.st_mode & S_IFMT == S_IFDIR else { return .unsafe }
        }
        guard let rootPath = Self.resolved(root.path), let folderPath = Self.resolved(folder.path),
              folderPath == rootPath + "/" + taskID.contractString else { return .unsafe }
        return .real(folder)
    }

    /// The path with every link in it followed, or nil.
    static func resolved(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    /// Where the snapshot with this hash is when it is a real folder in
    /// the task's real folder; nil otherwise, as for one that is missing.
    func realLocation(taskID: UUID, hash: String) -> URL? {
        guard case .real = taskFolder(taskID: taskID) else { return nil }
        let location = location(taskID: taskID, hash: hash)
        var info = stat()
        guard lstat(location.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return location
    }

    /// The names in the task's snapshot folder: each snapshot's hash, and
    /// any half-made copy. Empty when the task has no folder; nil when
    /// what is there is not a folder of ours or could not be read, so
    /// that a caller never takes "not read" for "nothing there".
    func names(taskID: UUID) -> [String]? {
        switch taskFolder(taskID: taskID) {
        case .absent: return []
        case .unsafe: return nil
        case .real(let folder): return (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.sorted()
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
        case .real(let taskFolder):
            for name in names where !name.isEmpty && !name.contains("/") && name != "." && name != ".." {
                Self.remove(taskFolder.appendingPathComponent(name, isDirectory: true))
            }
            guard let rest = self.names(taskID: taskID) else { return names }
            if rest.isEmpty { rmdir(taskFolder.path) }
            return names.filter(rest.contains)
        }
    }

    /// Removes the task's snapshots but the one with `hash`, the one the
    /// server recorded. A copy another take is still making (`.taking-`)
    /// is left to that take.
    func keepOnly(taskID: UUID, hash: String) {
        guard case .real(let taskFolder) = taskFolder(taskID: taskID) else { return }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: taskFolder.path)) ?? []
        for name in names where name != hash && !name.hasPrefix(".taking-") {
            Self.remove(taskFolder.appendingPathComponent(name, isDirectory: true))
        }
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

    /// Removes a snapshot or a half-made copy, giving write permission back
    /// to its folders first.
    /// A link is unlinked and never followed: nothing it leads to is
    /// listed, changed or removed.
    static func remove(_ folder: URL) {
        let manager = FileManager.default
        var info = stat()
        guard lstat(folder.path, &info) == 0 else { return }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            unlink(folder.path)
            return
        }
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        if let all = try? entries(folder, all: true) {
            for entry in all where entry.kind == .folder {
                try? manager.setAttributes(
                    [.posixPermissions: 0o700], ofItemAtPath: folder.appendingPathComponent(entry.path).path)
            }
        }
        try? manager.removeItem(at: folder)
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
