import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The per-run folders of runs on an API token (FR-069, ADR 0024 item 4):
/// `<support folder>/runs/<run id>`, of mode 0700, holding no secret. The
/// runner makes its run's folder and removes it when the run ends; the
/// helper removes every entry under `runs/` when it starts, so a run that
/// was killed leaves nothing for long.
///
/// Nothing here follows a symbolic link: a link is removed as a link, and
/// a `runs` that is a link is never written into.
public enum RunFolders {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        /// `runs`, or the run's folder, is there and is not a plain folder.
        case notAFolder(String)
        /// A system call failed, with its errno.
        case failed(call: String, path: String, errno: Int32)

        public var description: String {
            switch self {
            case .notAFolder(let path): "\(path) is not a plain folder"
            case .failed(let call, let path, let code): "\(call) \(path) failed: errno \(code)"
            }
        }
    }

    /// `<support folder>/runs`.
    public static func root(supportFolder: String) -> URL {
        URL(fileURLWithPath: supportFolder, isDirectory: true).appendingPathComponent("runs", isDirectory: true)
    }

    /// The folder of the run `runID`; nothing is made.
    public static func folder(supportFolder: String, runID: UUID) -> URL {
        root(supportFolder: supportFolder).appendingPathComponent(runID.uuidString.lowercased(), isDirectory: true)
    }

    /// Makes `folder` and its parent `runs`, each of mode 0700 whatever the
    /// umask. A `runs` that is a symbolic link, or a `folder` that is
    /// already there, is refused.
    public static func create(_ folder: URL) throws {
        let parent = folder.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parent.deletingLastPathComponent(), withIntermediateDirectories: true)
        try makePrivateFolder(parent, mayExist: true)
        try makePrivateFolder(folder, mayExist: false)
    }

    /// Removes `folder` and everything in it, never following a link.
    /// A folder that is not there is not an error.
    public static func remove(_ folder: URL) throws {
        var info = stat()
        guard lstat(folder.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw Failure.failed(call: "lstat", path: folder.path, errno: errno)
        }
        try FileManager.default.removeItem(atPath: folder.path)
    }

    /// Removes every entry under `<support folder>/runs`, and answers how
    /// many. When `runs` itself is a symbolic link, only the link goes.
    @discardableResult
    public static func removeAll(supportFolder: String) throws -> Int {
        let runs = root(supportFolder: supportFolder)
        var info = stat()
        guard lstat(runs.path, &info) == 0 else {
            if errno == ENOENT { return 0 }
            throw Failure.failed(call: "lstat", path: runs.path, errno: errno)
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            try FileManager.default.removeItem(atPath: runs.path)
            return 0
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: runs.path)
        for name in names {
            // removeItem unlinks a link and never descends through one.
            try FileManager.default.removeItem(atPath: runs.appendingPathComponent(name).path)
        }
        return names.count
    }

    private static func makePrivateFolder(_ folder: URL, mayExist: Bool) throws {
        if mkdir(folder.path, 0o700) != 0 {
            let code = errno
            guard code == EEXIST, mayExist else {
                throw Failure.failed(call: "mkdir", path: folder.path, errno: code)
            }
            var info = stat()
            guard lstat(folder.path, &info) == 0 else {
                throw Failure.failed(call: "lstat", path: folder.path, errno: errno)
            }
            guard (info.st_mode & S_IFMT) == S_IFDIR else { throw Failure.notAFolder(folder.path) }
        }
        guard chmod(folder.path, 0o700) == 0 else {
            throw Failure.failed(call: "chmod", path: folder.path, errno: errno)
        }
    }
}
