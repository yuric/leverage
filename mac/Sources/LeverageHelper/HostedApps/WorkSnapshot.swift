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
/// lead the copy elsewhere. The copy is made the same way: the task's
/// snapshot folder is opened once and held (`HeldFolder`), and the copy is
/// made, made read-only, hashed, compared with the snapshot already there
/// and renamed relative to that descriptor, as every listing and removal
/// is. Only two kinds of path reach the C library: the support folder and
/// the work folder, which are where the helper is told to begin, and one
/// name of one entry (`isEntryName`) beside a descriptor held open.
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

        static let standard = Limits(entries: SnapshotArchive.maximumEntries, bytes: SnapshotArchive.maximumBytes)
    }

    let supportFolder: URL
    var limits: Limits = .standard
    /// Called once a task's folder is opened, before anything is listed or
    /// deleted in it: the tests change the folder's path here. Nil outside
    /// tests.
    var afterOpen: (@Sendable () -> Void)?
    /// Called by `take` once its copy is hashed, before it is published,
    /// with the copy's name in the task's folder: the tests replace the
    /// entry here. Nil outside tests.
    var afterHash: (@Sendable (String) -> Void)?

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
        /// when it is none, or its path holds a NUL, at which the C
        /// library would stop and open another folder.
        static func open(_ url: URL) -> OpenFolder? {
            guard !url.path.utf8.contains(0) else { return nil }
            let descriptor = Darwinish.open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            return descriptor < 0 ? nil : OpenFolder(descriptor)
        }

        /// Opens `url` as a folder that is not itself a link; the folders
        /// on its way may be links.
        static func openNotLink(_ url: URL) -> OpenFolder? {
            guard !url.path.utf8.contains(0) else { return nil }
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
            guard WorkSnapshot.isEntryName(name) else { return nil }
            let opened = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            return opened < 0 ? nil : OpenFolder(opened)
        }

        /// Atomically exchange two entries without following links at either name.
        func exchange(_ name: String, with other: String, in target: OpenFolder) -> Bool {
            guard WorkSnapshot.isEntryName(name), WorkSnapshot.isEntryName(other) else { return false }
            #if canImport(Darwin)
            return renameatx_np(descriptor, name, target.descriptor, other, UInt32(RENAME_SWAP)) == 0
            #else
            return Darwinish.renameat2?(descriptor, name, target.descriptor, other, 2 /* RENAME_EXCHANGE */) == 0
            #endif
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
            guard WorkSnapshot.isEntryName(name) else { return false }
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

        /// Makes the folder `name` here, for its owner alone, and opens
        /// it; nil when something of that name is there already.
        func makeFolder(_ name: String) -> OpenFolder? {
            guard WorkSnapshot.isEntryName(name), mkdirat(descriptor, name, 0o700) == 0 else { return nil }
            return child(name)
        }

        /// The folder `name` here, made when it is missing; nil when what
        /// is there is no folder, or a link.
        func folder(_ name: String) -> OpenFolder? {
            guard WorkSnapshot.isEntryName(name) else { return nil }
            if mkdirat(descriptor, name, 0o700) != 0 && errno != EEXIST { return nil }
            return child(name)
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
        // Never through a link put where the task's folder goes: the copy
        // is made, hashed, compared and renamed in the folder opened here.
        guard let held = makeTaskFolder(taskID: taskID) else { throw .copyFailed }
        let stagingName = ".taking-\(UUID().uuidString.lowercased())"
        let hash: String
        guard let staged = held.folder.makeFolder(stagingName) else { throw .copyFailed }
        defer { held.remove(stagingName, matching: staged) }
        do {
            try TreeCopy(limits: limits).contents(of: source, into: staged)
            try Self.makeReadOnly(staged)
            hash = try Self.hash(staged)
        } catch {
            throw error == .tooLarge ? .tooLarge : .copyFailed
        }
        afterHash?(stagingName)
        // The folder whose bytes were hashed, kept open: the copy just
        // made, or the snapshot already there when it has the same hash.
        let hashed: OpenFolder
        let fresh: Bool
        guard held.folder.child(stagingName)?.isSame(as: staged) == true else {
            throw .copyFailed
        }
        guard isInPlace(held, taskID: taskID) else { throw .copyFailed }
        if let present = held.folder.child(hash) {
            if (try? Self.hash(present)) == hash {
                hashed = present
            } else {
                // Repair the recorded path atomically. Set aside the
                // damaged directory until the server records the repair
                // and keepOnly retires the obsolete copies.
                let displaced = ".damaged-\(UUID().uuidString.lowercased())"
                guard held.exchange(stagingName, with: hash),
                      held.folder.child(stagingName)?.isSame(as: present) == true,
                      held.rename(stagingName, to: displaced),
                      held.folder.child(displaced)?.isSame(as: present) == true else { throw .copyFailed }
                hashed = staged
            }
            // A prior submission may already refer to this path. Keep
            // the repaired copy there even if this submission is refused.
            fresh = false
        } else {
            guard held.rename(stagingName, to: hash) else { throw .copyFailed }
            hashed = staged
            fresh = true
        }
        // The path answered must lead to the very folder that was hashed.
        // A rename goes by name, so an entry put in the copy's place after
        // it was hashed would be published under its hash; and the task's
        // folder must still be where it was opened. Each is compared as
        // the same object (device and inode) with what is held open.
        guard isInPlace(held, taskID: taskID), let published = held.folder.child(hash),
              published.isSame(as: hashed) else {
            if fresh { held.remove(hash, matching: staged) }
            throw .copyFailed
        }
        return (hash, location(taskID: taskID, hash: hash), fresh)
    }

    /// The task's snapshot folder, made with the snapshot root when either
    /// is missing, opened and held: each is made and opened by its one
    /// name in the folder above it, never through a link. Nil when either
    /// is a link or no folder, or cannot be made.
    private func makeTaskFolder(taskID: UUID) -> HeldFolder? {
        try? FileManager.default.createDirectory(
            at: supportFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = taskID.contractString
        guard let support = OpenFolder.open(supportFolder),
              let rootFolder = support.folder(root.lastPathComponent),
              let folder = rootFolder.folder(name) else { return nil }
        afterOpen?()
        return HeldFolder(root: rootFolder, folder: folder, name: name)
    }

    /// Whether the task's folder path still leads to the folder held.
    private func isInPlace(_ held: HeldFolder, taskID: UUID) -> Bool {
        guard let rootFolder = OpenFolder.openNotLink(root), let now = rootFolder.child(held.name) else { return false }
        return now.isSame(as: held.folder)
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

        /// Empty only the directory held open by this take. Never reopen
        /// a name for recursive removal after checking its identity.
        func remove(_ name: String, matching owned: OpenFolder) {
            guard folder.child(name)?.isSame(as: owned) == true else { return }
            fchmod(owned.descriptor, 0o700)
            for entry in owned.names() ?? [] { owned.removeEntry(entry) }
            if folder.child(name)?.isSame(as: owned) == true {
                unlinkat(folder.descriptor, name, AT_REMOVEDIR)
            }
        }

        func rename(_ name: String, to other: String) -> Bool {
            guard WorkSnapshot.isEntryName(name), WorkSnapshot.isEntryName(other) else { return false }
            #if canImport(Darwin)
            return renameatx_np(folder.descriptor, name, folder.descriptor, other, UInt32(RENAME_EXCL)) == 0
            #else
            return Darwinish.renameat2?(folder.descriptor, name, folder.descriptor, other, 1 /* RENAME_NOREPLACE */) == 0
            #endif
        }

        /// Swaps two entries without deleting either, including if a
        /// name changes hands during publication.
        func exchange(_ name: String, with other: String) -> Bool {
            folder.exchange(name, with: other, in: folder)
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

    /// The hash, as it is now, of the task's snapshot named `hash`, read
    /// through the task's folder held open; nil when it is no real folder
    /// there or cannot be read.
    func currentHash(taskID: UUID, hash: String) -> String? {
        guard case .real(let held) = taskFolder(taskID: taskID), let snapshot = held.folder.child(hash) else {
            return nil
        }
        return try? Self.hash(snapshot)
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
    /// names were listed stays. The names are checked, all of them, before
    /// anything is deleted: with one that is no entry's name
    /// (`isEntryName`) among them nothing is deleted, and all are
    /// answered.
    func remove(names: [String], taskID: UUID) -> [String] {
        guard names.allSatisfy(Self.isEntryName) else { return names }
        switch taskFolder(taskID: taskID) {
        case .absent: return []
        case .unsafe: return names
        case .real(let held):
            for name in names { held.remove(name) }
            guard let rest = held.names() else { return names }
            if rest.isEmpty { held.removeIfEmpty() }
            return names.filter(rest.contains)
        }
    }

    /// A name of one entry of a folder, the only kind of name given to the
    /// C library beside a descriptor: not empty, no path (`/`), not the
    /// folder or its parent (`.`, `..`), and no NUL, at which the C
    /// library would stop reading and take what stands before it for the
    /// name (`..` of a name that begins with `..` and a NUL). Every name
    /// read from a note or made from a request is checked here before it
    /// names anything.
    static func isEntryName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.utf8.contains { $0 == 0 || $0 == UInt8(ascii: "/") }
    }

    /// Removes the task's snapshots but the one with `hash`, the one the
    /// server recorded. A copy another take is still making (`.taking-`)
    /// is left to that take.
    func keepOnly(taskID: UUID, hash: String) {
        guard case .real(let held) = taskFolder(taskID: taskID), let names = held.names() else { return }
        for name in names where name != hash && !name.hasPrefix(".taking-") { held.remove(name) }
    }

    // MARK: - The hash

    /// The canonical archive's SHA-256, in lower-case hex, of the folder
    /// at `folder`, links on the way to it followed.
    static func hash(_ folder: URL) throws(Failure) -> String {
        guard let opened = OpenFolder.open(folder) else { throw .copyFailed }
        return try hash(opened)
    }

    /// The canonical archive's SHA-256 of the opened folder, everything
    /// under it read relative to its descriptor and never through a link.
    static func hash(_ folder: OpenFolder) throws(Failure) -> String {
        var archive = SnapshotArchive()
        for (entry, content) in try walk(folder, all: false, hashing: true) {
            switch entry.kind {
            case .folder:
                archive.append(path: entry.path, entry: .directory)
            case .file(let executable):
                guard let content else { throw .copyFailed }
                archive.append(path: entry.path, entry: .file(executable: executable, digest: content))
            case .link(let target):
                archive.append(path: entry.path, entry: .link(target: target))
            }
        }
        return archive.digest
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
    static func entries(_ folder: URL, all: Bool = false) throws(Failure) -> [Entry] {
        guard let opened = OpenFolder.open(folder) else { throw .copyFailed }
        return try walk(opened, all: all, hashing: false).map(\.entry)
    }

    /// Every entry under the opened folder in the archive's order, each
    /// regular file with the hash of its bytes when `hashing`. Each entry
    /// is read relative to its folder's descriptor, never through a link.
    private static func walk(
        _ folder: OpenFolder, all: Bool, hashing: Bool
    ) throws(Failure) -> [(entry: Entry, content: String?)] {
        var found: [(entry: Entry, content: String?)] = []
        func descend(_ folder: OpenFolder, _ relative: String) throws(Failure) {
            try folder.forEachName { (name: String) throws(Failure) in
                if !all && isExcluded(name: name) { return }
                let path = relative.isEmpty ? name : relative + "/" + name
                var info = stat()
                guard fstatat(folder.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw .copyFailed }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    guard let inner = folder.child(name) else { throw .copyFailed }
                    found.append((Entry(path: path, kind: .folder), nil))
                    try descend(inner, path)
                case S_IFREG:
                    let content = try hashing ? fileHash(name, in: folder) : nil
                    found.append((Entry(path: path, kind: .file(executable: info.st_mode & S_IXUSR != 0)), content))
                case S_IFLNK:
                    found.append((Entry(path: path, kind: .link(target: try linkTarget(name, in: folder))), nil))
                default:
                    return
                }
            }
        }
        try descend(folder, "")
        return found.sorted { $0.entry.path.utf8.lexicographicallyPrecedes($1.entry.path.utf8) }
    }

    /// Opens the regular file `name` of the folder for reading, never
    /// through a link; non-blocking, so a pipe put in its place cannot
    /// stall the read, and is refused as no regular file.
    static func openFile(_ name: String, in folder: OpenFolder) throws(Failure) -> (Int32, stat) {
        let descriptor = openat(folder.descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw .copyFailed }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw .copyFailed
        }
        return (descriptor, info)
    }

    private static func fileHash(_ name: String, in folder: OpenFolder) throws(Failure) -> String {
        let (input, _) = try openFile(name, in: folder)
        defer { close(input) }
        var hasher = SHA256Hasher()
        let size = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            let read = Darwinish.read(input, buffer, size)
            if read == 0 { break }
            guard read > 0 else { throw .copyFailed }
            hasher.update(Data(bytes: buffer, count: read))
        }
        return hasher.finalizeHex()
    }

    /// The target of the link `name` of the folder, as written.
    private static func linkTarget(_ name: String, in folder: OpenFolder) throws(Failure) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlinkat(folder.descriptor, name, &buffer, buffer.count - 1)
        guard length >= 0 else { throw .copyFailed }
        return String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    // MARK: - The copy

    /// Copies the opened tree entry by entry into the new folder `name`
    /// of `parent`, and answers that folder, opened: folders made, files
    /// copied byte by byte, links made again with their targets as
    /// written, anything else and the excluded names left out. Each entry
    /// is read relative to its folder's descriptor and written relative to
    /// the descriptor of the folder made for it, never through a link, so
    /// neither side can be led elsewhere by a path changed meanwhile.
    /// Names are read one at a time, and the copy throws `tooLarge` as
    /// soon as it passes `limits`, the excluded entries not counted; the
    /// names it leaves out are bounded by the same entry cap, so a folder
    /// of countless left-out names ends too.
    @discardableResult
    static func copyTree(
        from source: OpenFolder, to name: String, in parent: OpenFolder, limits: Limits
    ) throws(Failure) -> OpenFolder {
        try TreeCopy(limits: limits).folder(source, to: name, in: parent)
    }

    /// The same copy into `destination`, which it makes in the folder the
    /// path names, links on the way to that folder followed.
    static func copyTree(from source: OpenFolder, to destination: URL, limits: Limits) throws(Failure) {
        guard let parent = OpenFolder.open(destination.deletingLastPathComponent()) else { throw .copyFailed }
        try copyTree(from: source, to: destination.lastPathComponent, in: parent, limits: limits)
    }

    private final class TreeCopy {
        let limits: Limits
        var entries = 0
        var leftOut = 0
        var bytes: Int64 = 0

        init(limits: Limits) { self.limits = limits }

        @discardableResult
        func folder(_ source: OpenFolder, to name: String, in parent: OpenFolder) throws(Failure) -> OpenFolder {
            guard let made = parent.makeFolder(name) else { throw .copyFailed }
            try contents(of: source, into: made)
            return made
        }

        func contents(of source: OpenFolder, into destination: OpenFolder) throws(Failure) {
            try source.forEachName { (name: String) throws(Failure) in
                try entry(name, in: source, to: destination)
            }
        }

        private func entry(_ name: String, in source: OpenFolder, to destination: OpenFolder) throws(Failure) {
            if WorkSnapshot.isExcluded(name: name) { return try leaveOut() }
            var info = stat()
            guard fstatat(source.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw .copyFailed }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                try count()
                guard let child = source.child(name) else { throw .copyFailed }
                try folder(child, to: name, in: destination)
            case S_IFREG:
                try count()
                try file(name, in: source, to: destination)
            case S_IFLNK:
                try count()
                let target = try WorkSnapshot.linkTarget(name, in: source)
                guard symlinkat(target, destination.descriptor, name) == 0 else { throw .copyFailed }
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

        private func file(_ name: String, in source: OpenFolder, to destination: OpenFolder) throws(Failure) {
            let (input, info) = try WorkSnapshot.openFile(name, in: source)
            defer { close(input) }
            let mode: mode_t = info.st_mode & S_IXUSR != 0 ? 0o700 : 0o600
            let output = openat(
                destination.descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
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
    }

    /// Takes every write permission away from all in the opened folder,
    /// each folder after what is in it, and from the folder itself last,
    /// through descriptors opened without following a link.
    static func makeReadOnly(_ folder: OpenFolder) throws(Failure) {
        try folder.forEachName { (name: String) throws(Failure) in
            var info = stat()
            guard fstatat(folder.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw .copyFailed }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                guard let inner = folder.child(name) else { throw .copyFailed }
                try makeReadOnly(inner)
            case S_IFREG:
                let (file, info) = try openFile(name, in: folder)
                defer { close(file) }
                guard fchmod(file, info.st_mode & S_IXUSR != 0 ? 0o500 : 0o400) == 0 else { throw .copyFailed }
            default:
                return
            }
        }
        guard fchmod(folder.descriptor, 0o500) == 0 else { throw .copyFailed }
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
    #if canImport(Glibc)
    // Swift's Glibc overlay omits the GNU renameat2 declaration.
    typealias RenameAt2 = @convention(c) (Int32, UnsafePointer<CChar>, Int32, UnsafePointer<CChar>, UInt32) -> Int32
    static let renameat2: RenameAt2? = dlsym(nil, "renameat2").map { unsafeBitCast($0, to: RenameAt2.self) }
    #endif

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
