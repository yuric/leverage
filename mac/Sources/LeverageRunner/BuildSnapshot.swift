import Foundation
import LeverageKit
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The two in-memory walks of FR-218. Only Changes leaves the runner.
struct BuildSnapshot: Sendable {
    struct Changes: Sendable {
        let added, changed, removed, incomplete: [String]
    }

    struct Limits: Sendable {
        var seconds = 10.0
        var depth = 32
        var paths = 25_000
        var pathBytes = 4 << 20
        var bytes = 512 << 20
    }

    private struct Entry {
        let mode: mode_t // includes the kind
        var digest: String?
    }

    // Swift String equality merges distinct byte spellings on some volumes.
    private var entries: [[UInt8]: Entry] = [:]
    private var reasons: Set<Failure> = []
    private var listedEveryPath: Bool { reasons.isSubset(of: [.bytes]) }

    func changes(to after: Self) -> Changes {
        func paths(_ keys: [[UInt8]]) -> [String] {
            keys.sorted { $0.lexicographicallyPrecedes($1) }.map { String(decoding: $0, as: UTF8.self) }
        }
        // A missing path proves nothing if that side's listing is partial.
        // The byte cap only limits hashing. It leaves the listing intact.
        let added = listedEveryPath ? after.entries.keys.filter { entries[$0] == nil } : []
        let removed = after.listedEveryPath ? entries.keys.filter { after.entries[$0] == nil } : []
        let changed = entries.keys.filter { key in
            guard let old = entries[key], let new = after.entries[key] else { return false }
            return old.mode != new.mode || (old.digest != nil && new.digest != nil && old.digest != new.digest)
        }
        return Changes(added: paths(added), changed: paths(changed), removed: paths(removed),
                       incomplete: reasons.union(after.reasons).map(\.rawValue).sorted())
    }

    private static let workers = Workers(count: 8)

    static func capture(_ folder: URL, limits: Limits = .init(), rootDevice: dev_t? = nil) async -> Self {
        await workers.run(seconds: limits.seconds) { deadline in
            var walk = Walk(remaining: limits, deadline: deadline)
            return walk.capture(folder, rootDevice: rootDevice)
        }
    }

    /// A blocked filesystem call cannot be cancelled. Race a dedicated thread
    /// against a timer without joining it, retaining its slot until it exits.
    struct Workers: Sendable {
        private let slots: DispatchSemaphore
        init(count: Int) { slots = DispatchSemaphore(value: count) }

        private func tryAcquire() -> Bool { slots.wait(timeout: .now()) == .success }

        func run(seconds: Double, walk: @escaping @Sendable (DispatchTime) -> BuildSnapshot) async -> BuildSnapshot {
            guard tryAcquire() else {
                return BuildSnapshot(reasons: [.workers])
            }
            let deadline = DispatchTime.now() + seconds
            let (stream, result) = AsyncStream<BuildSnapshot>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let timer = DispatchSource.makeTimerSource()
            timer.schedule(deadline: deadline)
            timer.setEventHandler { result.yield(BuildSnapshot(reasons: [.time])) }
            timer.resume()
            defer { timer.cancel(); result.finish() }
            Thread.detachNewThread {
                let snapshot = walk(deadline)
                slots.signal()
                result.yield(snapshot)
            }
            for await snapshot in stream { return snapshot }
            return BuildSnapshot(reasons: [.cancelled])
        }
    }

    private enum Failure: String, Error {
        case workers = "No file walk worker available"
        case cancelled = "File walk cancelled"
        case time = "File walk time limit reached"
        case paths = "File walk path limit reached"
        case depth = "File walk depth limit reached"
        case device = "Skipped a mount point on another device"
        case bytes = "File walk byte limit reached"
        case unreadable = "Could not read part of the work folder"
    }

    private struct Walk {
        var remaining: Limits
        let deadline: DispatchTime
        var snapshot = BuildSnapshot()
        var device: dev_t?
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK

        mutating func capture(_ folder: URL, rootDevice: dev_t?) -> BuildSnapshot {
            do throws(Failure) {
                let root = try openRoot(folder)
                var info = stat()
                guard fstat(root, &info) == 0 else { close(root); throw Failure.unreadable }
                // A supplied device can only further restrict the walk.
                if rootDevice == nil || rootDevice == info.st_dev { device = info.st_dev }
                try directory(root, prefix: "", depth: 0)
            } catch {
                snapshot.reasons.insert(error)
            }
            return snapshot
        }

        private func excluded(_ name: String, in fd: Int32) -> Bool {
            if name == "." || name == ".." || name == ".git" { return true }
            #if canImport(Darwin)
            if name.lowercased() == ".git", fpathconf(fd, _PC_CASE_SENSITIVE) != 1 { return true }
            #endif
            return false
        }

        private func openRoot(_ folder: URL) throws(Failure) -> Int32 {
            guard DispatchTime.now() < deadline else { throw .time }
            var path = folder.path
            guard folder.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0) else { throw .unreadable }
            #if canImport(Darwin)
            // macOS spells temporary folders using these system aliases.
            if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
            #endif
            var fd = open("/", flags | O_DIRECTORY)
            guard fd >= 0 else { throw .unreadable }
            for component in path.utf8.split(separator: 47) {
                let name = String(decoding: component, as: UTF8.self)
                guard !excluded(name, in: fd) else { close(fd); throw .unreadable }
                let child = openat(fd, name, flags | O_DIRECTORY)
                close(fd)
                guard child >= 0 else { throw .unreadable }
                fd = child
            }
            return fd
        }

        /// Consumes fd, including on an error. Enumerate incrementally so a
        /// single enormous directory cannot bypass either path budget.
        mutating func directory(_ fd: Int32, prefix: String, depth: Int) throws(Failure) {
            guard let dir = fdopendir(fd) else { close(fd); throw .unreadable }
            defer { closedir(dir) }
            while true {
                guard DispatchTime.now() < deadline else { throw .time }
                errno = 0
                guard let item = readdir(dir) else {
                    if errno != 0 { throw .unreadable }
                    return
                }
                let name = withUnsafeBytes(of: &item.pointee.d_name) {
                    String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
                }
                guard let name else { throw .unreadable }
                if excluded(name, in: fd) { continue }
                let path = prefix + name
                guard remaining.paths > 0, path.utf8.count <= remaining.pathBytes else { throw .paths }
                remaining.paths -= 1
                remaining.pathBytes -= path.utf8.count
                do {
                    try visit(fd, name: name, path: path, depth: depth + 1)
                } catch {
                    if error == .time || error == .paths { throw error }
                    snapshot.reasons.insert(error)
                }
            }
        }

        mutating func visit(_ parent: Int32, name: String, path: String, depth: Int) throws(Failure) {
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw .unreadable }
            let key = Array(path.utf8)
            snapshot.entries[key] = Entry(mode: info.st_mode)
            guard info.st_dev == device else { throw .device }
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                guard info.st_size <= remaining.bytes, remaining.bytes > 0 else { throw .bytes }
                var bytes = [UInt8](repeating: 0, count: min(Int(PATH_MAX) + 1, remaining.bytes))
                let count = readlinkat(parent, name, &bytes, bytes.count)
                guard count >= 0 else { throw .unreadable }
                remaining.bytes -= count
                var actual = stat()
                guard fstatat(parent, name, &actual, AT_SYMLINK_NOFOLLOW) == 0 else { throw .unreadable }
                guard actual.st_dev == device else { throw .device }
                guard actual.st_ino == info.st_ino,
                      actual.st_mode == info.st_mode, actual.st_size == count else { throw .unreadable }
                snapshot.entries[key]?.digest = SHA256Hasher.hex(Data(bytes.prefix(count)))
            case S_IFDIR, S_IFREG:
                let folder = info.st_mode & S_IFMT == S_IFDIR
                let fd = openat(parent, name, flags | (folder ? O_DIRECTORY : 0))
                guard fd >= 0 else { throw .unreadable }
                var actual = stat()
                guard fstat(fd, &actual) == 0 else { close(fd); throw .unreadable }
                snapshot.entries[key] = Entry(mode: actual.st_mode)
                guard actual.st_dev == device else { close(fd); throw .device }
                guard actual.st_ino == info.st_ino,
                      actual.st_mode == info.st_mode else { close(fd); throw .unreadable }
                if folder {
                    guard depth < remaining.depth else { close(fd); throw .depth }
                    try directory(fd, prefix: path + "/", depth: depth)
                } else {
                    defer { close(fd) }
                    guard actual.st_mode & S_IFMT == S_IFREG else { throw .unreadable }
                    let digest = try hash(fd, size: actual.st_size)
                    snapshot.entries[key]?.digest = digest
                }
            default: break // Never read FIFOs, devices or sockets.
            }
        }

        mutating func hash(_ fd: Int32, size: off_t) throws(Failure) -> String {
            guard size >= 0, size <= remaining.bytes else { throw .bytes }
            var hash = SHA256Hasher()
            var unread = Int(size)
            var buffer = [UInt8](repeating: 0, count: min(unread, 64 << 10))
            while unread > 0 {
                guard DispatchTime.now() < deadline else { throw .time }
                let count = read(fd, &buffer, min(unread, buffer.count))
                guard count > 0 else { throw .unreadable }
                remaining.bytes -= count
                unread -= count
                hash.update(Data(buffer.prefix(count)))
            }
            var end = stat()
            guard fstat(fd, &end) == 0, end.st_size == size else { throw .unreadable }
            return hash.finalizeHex()
        }
    }
}
