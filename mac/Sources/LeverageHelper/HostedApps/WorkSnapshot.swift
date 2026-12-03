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
/// A work folder with more entries, or more bytes in its files, than
/// `limits` allows is not copied (`tooLarge`): the hosting service refuses
/// an image past the same caps (hosting-api.md, static site caps), and a
/// reference to a folder far larger than an app would otherwise fill the
/// support folder. A task keeps one snapshot: taking a new one removes the
/// task's earlier ones.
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

    /// Copies `work` into a read-only snapshot and answers its hash and
    /// path. A snapshot of the same bytes already taken for the task is
    /// kept and answered again; every other snapshot of the task is
    /// removed.
    func take(work: URL, taskID: UUID) throws(Failure) -> (hash: String, path: URL) {
        let source = work.resolvingSymlinksInPath()
        guard Self.isFolder(source) else { throw .notAFolder }
        try Self.measure(source, within: limits)
        let manager = FileManager.default
        let taskFolder = folder(taskID: taskID)
        let staging = taskFolder.appendingPathComponent(".taking-\(UUID().uuidString.lowercased())", isDirectory: true)
        do {
            try manager.createDirectory(
                at: taskFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Self.copyTree(from: source, to: staging)
            // The folder may have grown while it was copied.
            try Self.measure(staging, within: limits)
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
            removeOthers(taskID: taskID, keeping: final)
            return (hash, final)
        }
        Self.remove(final)
        do {
            try manager.moveItem(at: staging, to: final)
        } catch {
            Self.remove(staging)
            throw .copyFailed
        }
        removeOthers(taskID: taskID, keeping: final)
        return (hash, final)
    }

    /// Removes every snapshot of the task, and any half-made copy.
    func removeAll(taskID: UUID) {
        Self.remove(folder(taskID: taskID))
    }

    /// Removes the task's snapshots but `kept`. A copy another take is
    /// still making (`.taking-`) is left to that take.
    private func removeOthers(taskID: UUID, keeping kept: URL) {
        let taskFolder = folder(taskID: taskID)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: taskFolder.path)) ?? []
        for name in names where name != kept.lastPathComponent && !name.hasPrefix(".taking-") {
            Self.remove(taskFolder.appendingPathComponent(name, isDirectory: true))
        }
    }

    /// Throws `tooLarge` as soon as `folder` holds more entries, or more
    /// bytes of regular files, than `limits` allows, the excluded ones not
    /// counted; a walk of a far larger folder stops there.
    static func measure(_ folder: URL, within limits: Limits) throws(Failure) {
        var count = 0
        var bytes: Int64 = 0
        var pending = [folder.path]
        while let current = pending.popLast() {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: current) else { throw .copyFailed }
            for name in names where !isExcluded(name: name) {
                let full = current + "/" + name
                var info = stat()
                guard lstat(full, &info) == 0 else { throw .copyFailed }
                count += 1
                switch info.st_mode & S_IFMT {
                case S_IFDIR: pending.append(full)
                case S_IFREG: bytes += Int64(info.st_size)
                default: break
                }
                if count > limits.entries || bytes > limits.bytes { throw .tooLarge }
            }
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

    /// Copies the tree entry by entry: folders made, files copied (a clone
    /// on APFS), links made again with their targets as written, anything
    /// else left out.
    static func copyTree(from source: URL, to destination: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [
            .posixPermissions: 0o700,
        ])
        for entry in try entries(source) {
            let from = source.appendingPathComponent(entry.path)
            let to = destination.appendingPathComponent(entry.path)
            switch entry.kind {
            case .folder:
                try manager.createDirectory(at: to, withIntermediateDirectories: false, attributes: [
                    .posixPermissions: 0o700,
                ])
            case .file(let executable):
                try manager.copyItem(at: from, to: to)
                try manager.setAttributes([.posixPermissions: executable ? 0o700 : 0o600], ofItemAtPath: to.path)
            case .link(let target):
                try manager.createSymbolicLink(atPath: to.path, withDestinationPath: target)
            }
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
    static func remove(_ folder: URL) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: folder.path) else { return }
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
