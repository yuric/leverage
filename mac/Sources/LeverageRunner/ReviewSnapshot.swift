import Foundation
import LeverageKit
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The exception to the runner's support-folder exclusion for the exact snapshot
/// the workspace assigned to this review. A submitted work reference alone cannot
/// select a support directory (FR-173).
enum ReviewSnapshot {
    static func folder(reference: String, snapshots: URL, taskID: UUID, digest: String) -> URL? {
        guard digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        let task = snapshots.appendingPathComponent(taskID.contractString, isDirectory: true)
        let root = task.appendingPathComponent(digest, isDirectory: true)
        guard reference == root.path else { return nil }
        for directory in [snapshots.deletingLastPathComponent(), snapshots, task, root] {
            var info = stat()
            guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { return nil }
        }
        guard sealedDigest(root) == digest else { return nil }
        return root
    }

    private static func sealedDigest(_ root: URL) -> String? {
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0, rootInfo.st_mode & 0o222 == 0 else { return nil }
        // The enumerator skips directory symlinks. A failed read must never turn
        // an incomplete enumeration into a valid empty or partial archive.
        var readFailed = false
        guard let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
            options: [], errorHandler: { _, _ in readFailed = true; return false }) else { return nil }
        guard let canonical = realpath(root.path, nil) else { return nil }
        defer { free(canonical) }
        let resolvedRoot = String(cString: canonical) + "/"
        var entries: [(String, SnapshotArchive.Entry)] = []
        var remaining = SnapshotArchive.maximumBytes
        for case let url as URL in items {
            var info = stat()
            guard !Task.isCancelled, entries.count < SnapshotArchive.maximumEntries,
                  lstat(url.path, &info) == 0, info.st_dev == rootInfo.st_dev,
                  info.st_uid == rootInfo.st_uid else { return nil }
            let name = String(url.path.dropFirst(root.path.count + 1))
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                guard info.st_mode & 0o222 == 0 else { return nil }
                entries.append((name, .directory))
            case S_IFREG:
                guard info.st_mode & 0o222 == 0, info.st_nlink == 1,
                      info.st_size >= 0, Int64(info.st_size) <= remaining,
                      let digest = fileDigest(url, expected: info) else { return nil }
                remaining -= Int64(info.st_size)
                entries.append((name, .file(executable: info.st_mode & S_IXUSR != 0, digest: digest)))
            case S_IFLNK:
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path),
                      !target.hasPrefix("/"), let resolved = realpath(url.path, nil) else { return nil }
                defer { free(resolved) }
                guard String(cString: resolved).hasPrefix(resolvedRoot) else { return nil }
                entries.append((name, .link(target: target)))
            default: return nil
            }
        }
        guard !readFailed else { return nil }
        var archive = SnapshotArchive()
        for (path, entry) in entries.sorted(by: { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }) {
            archive.append(path: path, entry: entry)
        }
        return archive.digest
    }

    private static func fileDigest(_ url: URL, expected: stat) -> String? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var actual = stat()
        guard fstat(fd, &actual) == 0, actual.st_dev == expected.st_dev, actual.st_ino == expected.st_ino,
              actual.st_mode == expected.st_mode, actual.st_size == expected.st_size else { return nil }
        var remaining = Int64(actual.st_size)
        var hash = SHA256Hasher()
        do {
            while remaining > 0 {
                guard !Task.isCancelled, let data = try input.read(upToCount: Int(min(1 << 20, remaining))),
                      !data.isEmpty else { return nil }
                hash.update(data)
                remaining -= Int64(data.count)
            }
            guard try input.read(upToCount: 1)?.isEmpty != false else { return nil }
            return hash.finalizeHex()
        } catch { return nil }
    }
}
