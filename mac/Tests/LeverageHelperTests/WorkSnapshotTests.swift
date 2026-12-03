import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Writes a file, making its folders.
func write(_ text: String, to url: URL, executable: Bool = false) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
}

/// The fixed tree whose hash `golden_hash.py`-style reference computation
/// gives: the same entries, contents and modes.
func makeFixedTree(at root: URL) throws {
    try write("<h1>hi</h1>\n", to: root.appendingPathComponent("app/index.html"))
    try write("#!/bin/sh\necho hi\n", to: root.appendingPathComponent("app/run.sh"), executable: true)
    try FileManager.default.createSymbolicLink(
        atPath: root.appendingPathComponent("app/link").path, withDestinationPath: "index.html")
    try write("{\"stack\": \"static_site\"}\n", to: root.appendingPathComponent("leverage-app.json"))
    try FileManager.default.createDirectory(at: root.appendingPathComponent("empty"), withIntermediateDirectories: true)
    try write("dash\n", to: root.appendingPathComponent("a-b"))
    try write("dot\n", to: root.appendingPathComponent("a.b"))
}

@Suite("Work snapshot (FR-173, FR-174)")
struct WorkSnapshotTests {
    /// The fixed tree's hash, computed independently of this code by a
    /// Python rendering of the archive the type's documentation gives.
    static let goldenHash = "dffaef645d0225b114505bc7100a63e6b9d1e3f82db9f81f1cb56da9c65a911f"

    @Test("the hash of a fixed tree is the documented archive's, on every run")
    func goldenHash() throws {
        let folder = try TemporaryFolder(prefix: "snapshot-golden")
        let root = try folder.folder("work")
        try makeFixedTree(at: root)
        #expect(try WorkSnapshot.hash(root) == Self.goldenHash)
        #expect(try WorkSnapshot.hash(root) == Self.goldenHash)
    }

    @Test("entries are ordered by their paths' bytes, not by folder")
    func ordering() throws {
        let folder = try TemporaryFolder(prefix: "snapshot-order")
        let root = try folder.folder("work")
        try makeFixedTree(at: root)
        let paths = try WorkSnapshot.entries(root).map(\.path)
        #expect(paths == ["a-b", "a.b", "app", "app/index.html", "app/link", "app/run.sh", "empty", "leverage-app.json"])
    }

    @Test("two copies of the same tree, made apart, hash alike; write bits and times do not count")
    func stableAcrossCopies() throws {
        let folder = try TemporaryFolder(prefix: "snapshot-stable")
        let first = try folder.folder("first")
        let second = try folder.folder("second")
        try makeFixedTree(at: first)
        try makeFixedTree(at: second)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o444, .modificationDate: Date(timeIntervalSince1970: 0)],
            ofItemAtPath: second.appendingPathComponent("a-b").path)
        #expect(try WorkSnapshot.hash(first) == WorkSnapshot.hash(second))
    }

    @Test("a change of content, name, executable bit, link target or an added empty folder changes the hash",
          arguments: ["content", "rename", "executable", "link", "folder", "remove"])
    func sensitive(change: String) throws {
        let folder = try TemporaryFolder(prefix: "snapshot-change")
        let root = try folder.folder("work")
        try makeFixedTree(at: root)
        let before = try WorkSnapshot.hash(root)
        let files = FileManager.default
        switch change {
        case "content": try write("dash!\n", to: root.appendingPathComponent("a-b"))
        case "rename":
            try files.moveItem(at: root.appendingPathComponent("a-b"), to: root.appendingPathComponent("a_b"))
        case "executable":
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("a-b").path)
        case "link":
            try files.removeItem(at: root.appendingPathComponent("app/link"))
            try files.createSymbolicLink(atPath: root.appendingPathComponent("app/link").path, withDestinationPath: "run.sh")
        case "folder": try files.createDirectory(at: root.appendingPathComponent("more"), withIntermediateDirectories: true)
        default: try files.removeItem(at: root.appendingPathComponent("empty"))
        }
        #expect(try WorkSnapshot.hash(root) != before)
    }

    @Test("a snapshot is a read-only copy whose hash is the work folder's, kept under the task by its hash")
    func take() throws {
        let folder = try TemporaryFolder(prefix: "snapshot-take")
        let work = try folder.folder("work")
        let support = try folder.folder("support")
        try makeFixedTree(at: work)
        let snapshots = WorkSnapshot(supportFolder: support)
        defer { WorkSnapshot.remove(snapshots.root) }
        let task = UUID()
        let taken = try snapshots.take(work: work, taskID: task)
        #expect(taken.hash == Self.goldenHash)
        #expect(taken.path == snapshots.location(taskID: task, hash: Self.goldenHash))
        #expect(try WorkSnapshot.hash(taken.path) == taken.hash)
        // Read-only: nothing can be written or added.
        #expect(access(taken.path.appendingPathComponent("a-b").path, W_OK) != 0)
        #expect(!FileManager.default.createFile(atPath: taken.path.appendingPathComponent("new").path, contents: Data()))
        // The link is a link, not what it names.
        #expect(try FileManager.default.destinationOfSymbolicLink(
            atPath: taken.path.appendingPathComponent("app/link").path) == "index.html")
        // The same bytes again answer the same snapshot; a change, another.
        #expect(try snapshots.take(work: work, taskID: task).path == taken.path)
        try write("changed\n", to: work.appendingPathComponent("a-b"))
        let again = try snapshots.take(work: work, taskID: task)
        #expect(again.hash != taken.hash)
        // Taking one touches no other: the server has not recorded it yet.
        #expect(try WorkSnapshot.hash(taken.path) == taken.hash, "the earlier snapshot is kept, unchanged")
        // A task keeps one snapshot, the recorded one: the others are removed.
        snapshots.keepOnly(taskID: task, hash: again.hash)
        #expect(!FileManager.default.fileExists(atPath: taken.path.path), "the earlier snapshot is removed")
        let left = try FileManager.default.contentsOfDirectory(atPath: snapshots.folder(taskID: task).path)
        #expect(left == [again.hash])
    }

    @Test("a work reference that is no folder is refused as not a folder")
    func notAFolder() throws {
        let folder = try TemporaryFolder(prefix: "snapshot-missing")
        let support = try folder.folder("support")
        let snapshots = WorkSnapshot(supportFolder: support)
        #expect(throws: WorkSnapshot.Failure.notAFolder) {
            try snapshots.take(work: folder.url.appendingPathComponent("absent"), taskID: UUID())
        }
        let file = folder.url.appendingPathComponent("file")
        try write("x", to: file)
        #expect(throws: WorkSnapshot.Failure.notAFolder) { try snapshots.take(work: file, taskID: UUID()) }
    }

    @Test("a file the helper cannot read fails the copy, and nothing half-made is left")
    func copyFails() throws {
        let folder = try TemporaryFolder(prefix: "snapshot-unreadable")
        let work = try folder.folder("work")
        let support = try folder.folder("support")
        try makeFixedTree(at: work)
        let secret = work.appendingPathComponent("unreadable")
        try write("x", to: secret)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: secret.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secret.path) }
        let snapshots = WorkSnapshot(supportFolder: support)
        let task = UUID()
        #expect(throws: WorkSnapshot.Failure.copyFailed) { try snapshots.take(work: work, taskID: task) }
        #expect((try? FileManager.default.contentsOfDirectory(atPath: snapshots.folder(taskID: task).path)) == [])
    }
}
