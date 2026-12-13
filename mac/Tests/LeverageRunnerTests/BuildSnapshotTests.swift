import Foundation
import LeverageTestSupport
import Testing
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@testable import LeverageRunner

@Suite("Build file changes (FR-218)", .timeLimit(.minutes(Patience.minutes(1))))
struct BuildSnapshotTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var folder: URL { root.appendingPathComponent("work") }
    private let files = FileManager.default

    private func write(_ name: String, _ value: String = "") throws {
        try Data(value.utf8).write(to: folder.appendingPathComponent(name))
    }

    @Test("Compares bytes, mode, kind and link text, including ignored paths but never link destinations or .git")
    func comparison() async throws {
        defer { try? files.removeItem(at: root) }
        for name in ["nested/.git", ".git"] {
            try files.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try write(".gitignore", "*.bin")
        try write("old")
        try write("file", "one")
        let file = folder.appendingPathComponent("file")
        let time = try #require(try files.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        try write("execute")
        let mode = folder.appendingPathComponent("execute")
        #expect(chmod(mode.path, 0o600) == 0)
        let pipe = folder.appendingPathComponent("pipe")
        #expect(mkfifo(pipe.path, 0o600) == 0)
        let link = folder.appendingPathComponent("link")
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: "missing")
        try files.createSymbolicLink(at: folder.appendingPathComponent("parent"), withDestinationURL: root)
        let before = await BuildSnapshot.capture(folder)
        try files.removeItem(at: folder.appendingPathComponent("old"))
        try write("file", "two")
        try files.setAttributes([.modificationDate: time], ofItemAtPath: file.path)
        #expect(chmod(mode.path, 0o700) == 0)
        try files.removeItem(at: pipe)
        try write("pipe")
        try files.removeItem(at: link)
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: "another")
        try write(".git/config")
        try write("nested/.git/log")
        try write("nested/output.bin")
        try write("a\nb")
        try Data().write(to: root.appendingPathComponent("outside"))
        let result = before.changes(to: await BuildSnapshot.capture(folder))
        #expect(result.added == ["a\nb", "nested/output.bin"])
        #expect(result.changed == ["execute", "file", "link", "pipe"])
        #expect(result.removed == ["old"])
        #expect(result.incomplete.isEmpty)
    }

    @Test("A symlink or dot component in the work path cannot redirect the walk")
    func refusedRoot() async throws {
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try write("keep")
        let before = await BuildSnapshot.capture(folder)
        let link = root.appendingPathComponent("link")
        try files.createSymbolicLink(at: link, withDestinationURL: root)
        let metadata = folder.appendingPathComponent(".git/objects")
        try files.createDirectory(at: metadata, withIntermediateDirectories: true)
        try write(".git/objects/secret")
        for path in [metadata, link, link.appendingPathComponent("work"),
                     folder.appendingPathComponent("."), folder.appendingPathComponent("..")] {
            let result = before.changes(to: await BuildSnapshot.capture(path))
            #expect(!result.incomplete.isEmpty)
            #expect(result.added.isEmpty && result.removed.isEmpty)
        }
    }

    @Test("A mixed-case Git directory is excluded on a case-insensitive volume")
    func caseSensitivity() async throws {
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: folder.appendingPathComponent(".GiT"), withIntermediateDirectories: true)
        let insensitive = files.fileExists(atPath: folder.appendingPathComponent(".git").path)
        let before = await BuildSnapshot.capture(folder)
        try write(".GiT/config")
        let changes = before.changes(to: await BuildSnapshot.capture(folder))
        #expect(changes.incomplete.isEmpty)
        #expect(changes.added == (insensitive ? [] : [".GiT/config"]))
    }

    @Test("The walk reports a device boundary and records the mount point without its contents")
    func mountPoint() async throws {
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let before = await BuildSnapshot.capture(folder)
        try files.createDirectory(at: folder.appendingPathComponent("mount"), withIntermediateDirectories: false)
        try write("mount/outside")
        var info = stat()
        try #require(stat(folder.path, &info) == 0)
        let mounted = await BuildSnapshot.capture(folder, rootDevice: info.st_dev &+ 1)
        let changes = before.changes(to: mounted)
        #expect(changes.incomplete.contains { $0.contains("device") })
        #expect(changes.added == ["mount"])
    }

    @Test("Each limit gives a reason without inventing additions or removals from unread paths")
    func limits() async throws {
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: folder.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try write("a/b/c", "123")
        let full = await BuildSnapshot.capture(folder)
        let cases: [(BuildSnapshot.Limits, String)] = [
            (.init(depth: 1), "depth"), (.init(paths: 1), "path"), (.init(pathBytes: 2), "path"),
            (.init(bytes: 2), "byte"), (.init(seconds: 0), "time"),
        ]
        for (limits, reason) in cases {
            let partial = await BuildSnapshot.capture(folder, limits: limits)
            let result = full.changes(to: partial)
            #expect(result.incomplete.contains { $0.contains(reason) })
            #expect(result.removed.isEmpty && result.changed.isEmpty)
            #expect(partial.changes(to: full).added.isEmpty)
        }
    }

    @Test("Over-budget content cannot hide other paths or consume the remaining budget")
    func oversizedContent() async throws {
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try write("large", "1234")
        try write("old")
        try write("small", "a")
        try files.createSymbolicLink(atPath: folder.appendingPathComponent("link").path,
                                     withDestinationPath: "a long target")
        let before = await BuildSnapshot.capture(folder, limits: .init(bytes: 1))
        try files.removeItem(at: folder.appendingPathComponent("old"))
        try write("added")
        try write("small", "b")
        let result = before.changes(to: await BuildSnapshot.capture(folder, limits: .init(bytes: 1)))
        #expect(result.incomplete.contains { $0.contains("byte") })
        #expect(result.added == ["added"])
        #expect(result.removed == ["old"])
        #expect(result.changed == ["small"])
    }

    @Test("A blocked worker does not delay the caller or surrender its slot until it exits")
    func timeout() async throws {
        let workers = BuildSnapshot.Workers(count: 1)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let empty = await BuildSnapshot.capture(folder)
        let timedOut = await workers.run(seconds: 0.05) { _ in
            gate.wait()
            return empty
        }
        let refused = await workers.run(seconds: 1) { _ in
            Issue.record("The blocked worker still owns the only slot")
            return empty
        }
        #expect(timedOut.changes(to: refused).incomplete.contains { $0.contains("time") })
        #expect(timedOut.changes(to: refused).incomplete.contains { $0.contains("worker") })
    }
}
