#if LEVERAGE_GUEST_REHEARSAL
import Foundation
import LeverageKit
import Testing
@testable import LeverageApp

@Suite("Private rehearsal checkpoint")
struct RehearsalCheckpointTests {
    @Test("a complete checkpoint accepts only its original signed version and disk files")
    func diskIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let guest = root.appendingPathComponent("guest")
        try FileManager.default.createDirectory(at: guest, withIntermediateDirectories: true)
        let disk = guest.appendingPathComponent("workspace.raw")
        let efi = guest.appendingPathComponent("efi")
        try Data("fixture".utf8).write(to: disk)
        try Data("efi".utf8).write(to: efi)
        let taskID = UUID()
        let workspace = UUID()
        let event = EventRecord(id: UUID(), workspaceID: workspace, seq: 16, at: Date(), type: .taskCreated,
                                actorKind: .owner, taskID: taskID)

        #expect(throws: (any Error).self) { try RehearsalCheckpoint.load(from: root, source: "build-a") }
        let task = RehearsalTask(id: taskID, title: "Fixture", events: [event])
        try RehearsalCheckpoint.save(task, to: root, source: "build-a")
        #expect(try RehearsalCheckpoint.load(from: root, source: "build-a").task == task)
        #expect(throws: (any Error).self) { try RehearsalCheckpoint.load(from: root, source: "build-b") }
        let checkpoint = root.appendingPathComponent("fixture.json")
        let detachedCheckpoint = root.appendingPathComponent("detached.json")
        try FileManager.default.moveItem(at: checkpoint, to: detachedCheckpoint)
        try FileManager.default.createSymbolicLink(at: checkpoint, withDestinationURL: detachedCheckpoint)
        #expect(throws: (any Error).self) { try RehearsalCheckpoint.claim(in: root, source: "build-a") }
        try FileManager.default.removeItem(at: checkpoint)
        try FileManager.default.moveItem(at: detachedCheckpoint, to: checkpoint)

        let extraLink = guest.appendingPathComponent("disk-link.raw")
        try FileManager.default.linkItem(at: disk, to: extraLink)
        #expect(throws: (any Error).self) { try RehearsalCheckpoint.claim(in: root, source: "build-a") }
        try FileManager.default.removeItem(at: extraLink)

        let originalEFI = guest.appendingPathComponent("other-efi")
        try FileManager.default.moveItem(at: efi, to: originalEFI)
        try Data("replacement".utf8).write(to: efi)
        #expect(throws: (any Error).self) { try RehearsalCheckpoint.claim(in: root, source: "build-a") }
        try FileManager.default.removeItem(at: efi)
        try FileManager.default.moveItem(at: originalEFI, to: efi)

        #expect(try RehearsalCheckpoint.claim(in: root, source: "build-a") == task)
        #expect(throws: (any Error).self) { try RehearsalCheckpoint.load(from: root, source: "build-a") }
        try RehearsalCheckpoint.save(task, to: root, source: "build-a")

        try FileManager.default.moveItem(at: disk, to: guest.appendingPathComponent("other.raw"))
        try Data("replacement".utf8).write(to: disk)
        #expect(throws: (any Error).self) { try RehearsalCheckpoint.load(from: root, source: "build-a") }
    }
}
#endif
