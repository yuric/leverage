import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The per-run folders of runs on an API token (FR-069, ADR 0024 item 4).
@Suite("Run folders")
struct RunFoldersTests {
    private func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? Int)
    }

    @Test("a run's folder and its parent are made with mode 0700, and a second make of it is refused")
    func createdPrivate() throws {
        let folder = try TemporaryFolder(prefix: "run-folders")
        let support = folder.url.appendingPathComponent("support").path
        let run = RunFolders.folder(supportFolder: support, runID: UUID())

        try RunFolders.create(run)

        #expect(run.deletingLastPathComponent().lastPathComponent == "runs")
        #expect(try mode(run) == 0o700)
        #expect(try mode(RunFolders.root(supportFolder: support)) == 0o700)
        // A second run with the same id is refused, never shared.
        #expect(throws: RunFolders.Failure.self) { try RunFolders.create(run) }

        try Data("x".utf8).write(to: run.appendingPathComponent("state.db"))
        try RunFolders.remove(run)
        #expect(!FileManager.default.fileExists(atPath: run.path))
        try RunFolders.remove(run)
    }

    @Test("a runs folder that is a link is never written into")
    func linkedRootRefused() throws {
        let folder = try TemporaryFolder(prefix: "run-folders")
        let support = try folder.folder("support")
        let elsewhere = try folder.folder("elsewhere")
        try FileManager.default.createSymbolicLink(
            at: RunFolders.root(supportFolder: support.path), withDestinationURL: elsewhere)

        #expect(throws: RunFolders.Failure.self) {
            try RunFolders.create(RunFolders.folder(supportFolder: support.path, runID: UUID()))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }

    @Test("removing every run's folder empties runs and never follows a link out of it")
    func removeAllStaysInside() throws {
        let folder = try TemporaryFolder(prefix: "run-folders")
        let support = try folder.folder("support")
        let outside = try folder.folder("outside")
        let kept = outside.appendingPathComponent("kept.txt")
        try Data("kept".utf8).write(to: kept)

        let first = RunFolders.folder(supportFolder: support.path, runID: UUID())
        try RunFolders.create(first)
        try FileManager.default.createSymbolicLink(
            at: first.appendingPathComponent("link-out"), withDestinationURL: outside)
        let root = RunFolders.root(supportFolder: support.path)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("top-link"), withDestinationURL: outside)
        try Data().write(to: root.appendingPathComponent("stray-file"))

        #expect(try RunFolders.removeAll(supportFolder: support.path) == 3)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(try RunFolders.removeAll(supportFolder: folder.url.appendingPathComponent("none").path) == 0)
    }

    @Test("a runs that is a link is removed as a link, and what it points at is kept")
    func removeAllLinkedRoot() throws {
        let folder = try TemporaryFolder(prefix: "run-folders")
        let support = try folder.folder("support")
        let outside = try folder.folder("outside")
        try Data("kept".utf8).write(to: outside.appendingPathComponent("kept.txt"))
        let root = RunFolders.root(supportFolder: support.path)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: outside)

        #expect(try RunFolders.removeAll(supportFolder: support.path) == 0)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: root.path)) == nil)
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("kept.txt").path))
    }
}
