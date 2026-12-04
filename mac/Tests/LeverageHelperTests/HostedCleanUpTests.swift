import Foundation
import LeverageKit
import LeverageTestSupport
import Testing
@testable import LeverageHelper

/// A removal's clean-up that could not finish is done again later
/// (FR-187). Whatever happens in between, it takes only what the removed
/// app had, and it is never dropped while something of that is left.
extension HostedRig {
    var cleanUpMarker: URL { hosted.cleanUpNote(task) }

    var snapshotsFolder: URL { WorkSnapshot(supportFolder: rig.support).folder(taskID: task) }

    func cleanUpList() throws -> HostedApps.CleanUpList {
        try JSONDecoder().decode(HostedApps.CleanUpList.self, from: Data(contentsOf: cleanUpMarker))
    }

    /// An app deployed and then removed whole, under the docker scenario
    /// given: answers the snapshot's hash and the image's digest.
    func deployedThenRemoved(during scenario: String) async throws -> (hash: String, digest: String) {
        let (hash, digest) = try await snapshotAndBuild()
        #expect(await hosted.perform(request(.deployApp, digest: digest)))
        try self.scenario(scenario)
        #expect(await hosted.handle(request(.removeApp, scope: .app))?.outcome == .finished)
        return (hash, digest)
    }

    /// The same work submitted again for a deploy added again: a new
    /// action, the folder not touched. Answers the hash recorded.
    func resubmit(as action: UUID) async throws -> String {
        let calls = rig.calls(.recordWorkSnapshot).count
        #expect(await hosted.perform(helperRequest(.snapshotWork, params: HelperRequestParams(
            taskID: task, actionID: action, workReference: work.path))))
        #expect(rig.calls(.recordWorkSnapshot).count == calls + 1)
        return try #require(body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash)
    }

    func build(as action: UUID, hash: String) async -> Bool {
        await hosted.perform(helperRequest(.buildImage, params: HelperRequestParams(
            taskID: task, actionID: action, snapshotHash: hash, catalogEntry: catalogEntry)))
    }

    /// Any hosted request: each does the clean-ups left pending first.
    func anotherRequest() async {
        _ = await hosted.handle(request(.setShare, shared: true))
    }
}

@Suite("Hosted apps: a pending clean-up takes only the removed app's (FR-187)")
struct HostedPendingCleanUpTests {
    @Test("the same work submitted again keeps its snapshot through the retries of an earlier clean-up")
    func unchangedResubmissionKeepsItsSnapshot() async throws {
        let hosted = try HostedRig()
        let (hash, digest) = try await hosted.deployedThenRemoved(during: #"{"engine": "down"}"#)
        #expect(FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path), "Docker was stopped")
        #expect(try hosted.cleanUpList().snapshots == [], "the snapshot's deletion is recorded")
        #expect(!FileManager.default.fileExists(atPath: hosted.snapshotsFolder.path))

        let replacement = UUID()
        #expect(try await hosted.resubmit(as: replacement) == hash, "unchanged work has the same hash")
        let snapshot = hosted.snapshotsFolder.appendingPathComponent(hash)
        #expect(WorkSnapshot.isFolder(snapshot))
        // Docker still stopped: the clean-up is tried again, and again.
        await hosted.anotherRequest()
        await hosted.anotherRequest()
        #expect(WorkSnapshot.isFolder(snapshot), "the reviewed snapshot is the replacement's now")
        #expect(FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path))

        try hosted.scenario("{}")
        #expect(await hosted.build(as: replacement, hash: hash), "it builds: not snapshot_changed")
        await hosted.anotherRequest()
        #expect(WorkSnapshot.isFolder(snapshot))
        #expect(hosted.localImages().contains(DockerTool.localTag(taskID: hosted.task, digest: digest)))
        #expect(!FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path), "the clean-up is done")
    }

    @Test("a snapshot the clean-up could not delete yet, taken over by the same work submitted again, is kept")
    func snapshotFoundAgainIsKept() async throws {
        let hosted = try HostedRig()
        let (hash, _) = try await hosted.snapshotAndBuild()
        // A note as a helper that stopped before deleting anything left it.
        try FileManager.default.createDirectory(at: hosted.hosted.cleanUpFolder, withIntermediateDirectories: true)
        try JSONEncoder().encode(HostedApps.CleanUpList(snapshots: [hash], images: nil))
            .write(to: hosted.cleanUpMarker)
        try hosted.scenario(#"{"engine": "down"}"#)
        // The retry runs before the snapshot is taken, and removes it; the
        // take then makes it again, and the note no longer lists it.
        #expect(try await hosted.resubmit(as: UUID()) == hash)
        let list = try hosted.cleanUpList()
        #expect(list.snapshots == [])
        #expect(list.keptSnapshots == [hash])
        await hosted.anotherRequest()
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)))
    }

    @Test("an image built again from the same work keeps its tag when the earlier clean-up could not remove it")
    func sameImageBuiltAgainIsKept() async throws {
        let hosted = try HostedRig()
        let (hash, digest) = try await hosted.deployedThenRemoved(during: #"{"image_rm": "fail"}"#)
        let tag = DockerTool.localTag(taskID: hosted.task, digest: digest)
        #expect(try hosted.cleanUpList().images?.contains(tag) == true, "listed, and not removed")
        let replacement = UUID()
        #expect(try await hosted.resubmit(as: replacement) == hash)
        #expect(await hosted.build(as: replacement, hash: hash))
        #expect(body(of: hosted) == digest, "the same work builds the same image")
        let list = try hosted.cleanUpList()
        #expect(list.images == [], "the tags are the new build's")
        #expect(Set(list.keptImages ?? []) == [tag, DockerTool.buildingTag(taskID: hosted.task)])
        // Docker removes images again: the clean-up ends and takes neither.
        try hosted.scenario("{}")
        await hosted.anotherRequest()
        #expect(hosted.localImages().contains(tag))
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)))
        #expect(!FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path))
    }

    private func body(of hosted: HostedRig) -> String? {
        hosted.body(.recordImageDigest, as: RecordImageDigestRequest.self)?.imageDigest
    }

    @Test("images Docker could not list when the app went are listed later without those built since")
    func imagesListedLateSpareTheReplacement() async throws {
        let hosted = try HostedRig()
        let (hash, digest) = try await hosted.snapshotAndBuild()
        let tag = DockerTool.localTag(taskID: hosted.task, digest: digest)
        // A clean-up noted while Docker was stopped: its images not listed.
        try FileManager.default.createDirectory(at: hosted.hosted.cleanUpFolder, withIntermediateDirectories: true)
        try JSONEncoder().encode(HostedApps.CleanUpList(snapshots: [], images: nil)).write(to: hosted.cleanUpMarker)
        // The replacement's build ends before any retry lists the images.
        #expect(hosted.hosted.spare(taskID: hosted.task, images: [tag]))
        #expect(try hosted.cleanUpList().keptImages == [tag])
        await hosted.anotherRequest()
        #expect(hosted.localImages().contains(tag), "kept")
        #expect(!hosted.localImages().contains(DockerTool.buildingTag(taskID: hosted.task)), "the rest went")
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)))
        #expect(!FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path))
    }

    @Test("a retry planned before another request finished the clean-up takes nothing recorded since")
    func retryAfterTheCleanUpFinished() async throws {
        let hosted = try HostedRig()
        _ = try await hosted.deployedThenRemoved(during: #"{"engine": "down"}"#)
        try hosted.scenario("{}")
        // Two requests saw the clean-up pending. The first does it.
        await hosted.hosted.tasks.begin(hosted.task)
        await hosted.hosted.retryCleanUp(taskID: hosted.task)
        await hosted.hosted.tasks.end(hosted.task)
        #expect(!FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path))
        #expect(await hosted.hosted.tasks.pendingCleanUps().isEmpty)
        // A deploy added again records different work and builds it.
        try write("console.log('replacement')\n", to: hosted.work.appendingPathComponent("server.js"))
        let replacement = UUID()
        let hash = try await hosted.resubmit(as: replacement)
        #expect(await hosted.build(as: replacement, hash: hash))
        let images = hosted.localImages()
        // The second, delayed, takes its turn only now.
        await hosted.hosted.tasks.begin(hosted.task)
        await hosted.hosted.retryCleanUp(taskID: hosted.task)
        await hosted.hosted.tasks.end(hosted.task)
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)))
        #expect(hosted.localImages() == images)
        #expect(!FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path), "no clean-up is begun")
    }

    @Test("a clean-up this helper still counts pending, finished meanwhile, is not begun again by the next request")
    func stalePendingIsNotBegunAgain() async throws {
        let hosted = try HostedRig()
        let (hash, _) = try await hosted.snapshotAndBuild()
        let images = hosted.localImages()
        await hosted.hosted.tasks.cleanUpPending(hosted.task)
        await hosted.anotherRequest()
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)))
        #expect(hosted.localImages() == images)
        #expect(await hosted.hosted.tasks.pendingCleanUps().isEmpty)
    }

    @Test("the app of the replacement removed in turn takes everything, spared before or not")
    func laterRemovalTakesAll() async throws {
        let hosted = try HostedRig()
        let (hash, _) = try await hosted.deployedThenRemoved(during: #"{"engine": "down"}"#)
        #expect(try await hosted.resubmit(as: UUID()) == hash)
        #expect(try hosted.cleanUpList().keptSnapshots == [hash])
        try hosted.scenario("{}")
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .app))?.outcome == .finished)
        #expect(!FileManager.default.fileExists(atPath: hosted.snapshotsFolder.path))
        #expect(hosted.localImages().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path))
    }
}

@Suite("Hosted apps: a clean-up that cannot read is kept (FR-187)")
struct HostedUnreadableCleanUpTests {
    @Test("the names of a task's snapshots: none for no folder, unknown for one that cannot be read")
    func names() throws {
        let rig = try HelperRig(prefix: "hosted-names")
        let snapshots = WorkSnapshot(supportFolder: rig.support)
        let task = UUID()
        #expect(snapshots.names(taskID: task) == [], "no folder: nothing to remove")
        let folder = snapshots.folder(taskID: task)
        try FileManager.default.createDirectory(
            at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Not a folder: it cannot be listed, and it is there.
        try write("x", to: folder)
        #expect(snapshots.names(taskID: task) == nil)
        #expect(snapshots.remove(names: ["a"], taskID: task) == ["a"], "nothing is known to be gone")
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("b"), withIntermediateDirectories: true)
        #expect(snapshots.names(taskID: task) == ["b"])
        #expect(snapshots.remove(names: ["a", "b"], taskID: task) == [])
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test("a snapshot folder that cannot be read when the app goes keeps the clean-up, which is done once it can")
    func unreadableSnapshotsKeepTheCleanUp() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        // The task's snapshots are moved aside and a file put in their
        // place: the folder cannot be listed.
        let folder = hosted.snapshotsFolder
        let aside = folder.deletingLastPathComponent().appendingPathComponent("aside-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: folder, to: aside)
        try write("x", to: folder)
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .app))?.outcome == .finished)
        #expect(FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path), "the clean-up is not dropped")
        let list = try hosted.cleanUpList()
        #expect(list.snapshots == nil, "not listed yet")
        #expect(list.images == [], "the images are gone, and recorded so")
        await hosted.anotherRequest()
        #expect(FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path), "still unreadable, still kept")
        // The folder can be read again.
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: aside, to: folder)
        await hosted.anotherRequest()
        #expect(!FileManager.default.fileExists(atPath: folder.path), "the snapshots are removed")
        #expect(!FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path))
    }

    @Test("a clean-up note that cannot be read is neither begun anew nor dropped, and what is made meanwhile is kept on disk")
    func unreadableNote() async throws {
        let hosted = try HostedRig()
        let (hash, digest) = try await hosted.snapshotAndBuild()
        let tag = DockerTool.localTag(taskID: hosted.task, digest: digest)
        // A folder where the note goes: it is there, and cannot be read.
        try FileManager.default.createDirectory(at: hosted.cleanUpMarker, withIntermediateDirectories: true)
        #expect(hosted.hosted.pendingCleanUp(hosted.task) == .unreadable)
        // The same work is submitted and built again meanwhile.
        let replacement = UUID()
        #expect(try await hosted.resubmit(as: replacement) == hash)
        #expect(await hosted.build(as: replacement, hash: hash))
        #expect(FileManager.default.fileExists(atPath: hosted.hosted.keptNote(hosted.task).path), "kept on disk")
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)), "nothing is taken")
        #expect(FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path))
        // The note can be read again: it lists what the removed app had.
        // The helper was started again in between.
        try FileManager.default.removeItem(at: hosted.cleanUpMarker)
        try JSONEncoder().encode(HostedApps.CleanUpList(snapshots: [hash.uppercased(), "older"], images: [tag]))
            .write(to: hosted.cleanUpMarker)
        try FileManager.default.createDirectory(
            at: hosted.snapshotsFolder.appendingPathComponent("older"), withIntermediateDirectories: true)
        let restarted = HostedApps(
            api: hosted.rig.api, hosting: hosted.service.client(), settings: hosted.rig.settings, timings: fastHosted,
            log: quietLog)
        _ = await restarted.handle(hosted.request(.setShare, shared: true))
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)), "kept through the restart")
        #expect(!FileManager.default.fileExists(atPath: hosted.snapshotsFolder.appendingPathComponent("older").path))
        #expect(hosted.localImages().contains(tag))
        #expect(!FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path))
        #expect(!FileManager.default.fileExists(atPath: hosted.hosted.keptNote(hosted.task).path))
    }

    @Test("a snapshot that cannot be kept from a pending clean-up on disk is not reported to the server")
    func undurableSpareIsNotReported() async throws {
        let hosted = try HostedRig()
        try FileManager.default.createDirectory(at: hosted.cleanUpMarker, withIntermediateDirectories: true)
        // Nor can the names be written beside the note.
        try FileManager.default.createDirectory(
            at: hosted.hosted.keptNote(hosted.task).appendingPathComponent("x"), withIntermediateDirectories: true)
        #expect(!(await hosted.hosted.perform(hosted.request(.snapshotWork))))
        #expect(hosted.rig.calls(.recordWorkSnapshot).isEmpty, "the server records nothing a restart could lose")
        #expect(hosted.body(.reportSnapshotFailed, as: ReportSnapshotFailedRequest.self)?.cause == .copyFailed)
        #expect(hosted.hosted.snapshots.names(taskID: hosted.task) == [], "the copy is not left behind")
    }

    @Test("the names kept beside a note, when they cannot be read, put the clean-up off; it is done once they can")
    func unreadableKeptNames() async throws {
        let hosted = try HostedRig()
        let (hash, digest) = try await hosted.snapshotAndBuild()
        let tag = DockerTool.localTag(taskID: hosted.task, digest: digest)
        try FileManager.default.createDirectory(at: hosted.hosted.cleanUpFolder, withIntermediateDirectories: true)
        try JSONEncoder().encode(HostedApps.CleanUpList(snapshots: [hash.uppercased(), "older"], images: [tag]))
            .write(to: hosted.cleanUpMarker)
        try FileManager.default.createDirectory(
            at: hosted.snapshotsFolder.appendingPathComponent("older"), withIntermediateDirectories: true)
        // The names a later deploy kept are there and cannot be read.
        let kept = hosted.hosted.keptNote(hosted.task)
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        #expect(hosted.hosted.keptNames(hosted.task) == nil)
        await hosted.anotherRequest()
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)), "nothing is deleted meanwhile")
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent("older")))
        #expect(hosted.localImages().contains(tag))
        #expect(FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path), "it stays pending")
        // They can be read again: the replacement's snapshot and image stay.
        try FileManager.default.removeItem(at: kept)
        try write([hash, tag].joined(separator: "\n"), to: kept)
        await hosted.anotherRequest()
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)))
        #expect(!FileManager.default.fileExists(atPath: hosted.snapshotsFolder.appendingPathComponent("older").path))
        #expect(hosted.localImages().contains(tag))
        #expect(!FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path))
        #expect(hosted.hosted.keptNames(hosted.task) == [], "no file is no names")
    }

    @Test("an image tag that differs in case from a kept tag is removed and the clean-up finishes")
    func caseSensitiveImageTags() async throws {
        let hosted = try HostedRig()
        let lower = DockerTool.buildingTag(taskID: hosted.task)
        let upper = lower.replacingOccurrences(of: ":building", with: ":BUILDING")
        let tags = [lower: "image-a", upper: "image-b"]
        try JSONEncoder().encode(tags).write(to: hosted.rig.tools.state.appendingPathComponent("docker-images.json"))
        try FileManager.default.createDirectory(at: hosted.hosted.cleanUpFolder, withIntermediateDirectories: true)
        let note = HostedApps.CleanUpList(snapshots: [], images: nil, keptImages: [lower])
        try JSONEncoder().encode(note).write(to: hosted.cleanUpMarker)
        await hosted.hosted.retryCleanUp(taskID: hosted.task)
        #expect(hosted.localImages() == [lower])
        #expect(hosted.hosted.pendingCleanUp(hosted.task) == .none)
    }

    @Test("a note that lists a name both to remove and as kept deletes nothing: the kept snapshot and image stay")
    func conflictingNote() async throws {
        let hosted = try HostedRig()
        let (hash, digest) = try await hosted.snapshotAndBuild()
        let tag = DockerTool.localTag(taskID: hosted.task, digest: digest)
        try write("ours\n", to: hosted.snapshotsFolder.appendingPathComponent("older/file.txt"))
        try FileManager.default.createDirectory(at: hosted.hosted.cleanUpFolder, withIntermediateDirectories: true)
        let notes = [
            HostedApps.CleanUpList(snapshots: [hash.uppercased(), "older"], images: [], keptSnapshots: [hash]),
            HostedApps.CleanUpList(snapshots: [hash, "older"], images: [], keptSnapshots: [hash]),
            HostedApps.CleanUpList(snapshots: ["older"], images: [tag], keptImages: [tag]),
            HostedApps.CleanUpList(snapshots: ["older", hash], images: [], keptImages: [hash]),
        ]
        for note in notes {
            #expect(note.conflicts && !note.isValid)
            try JSONEncoder().encode(note).write(to: hosted.cleanUpMarker)
            #expect(hosted.hosted.pendingCleanUp(hosted.task) == .unreadable)
            await hosted.anotherRequest()
            #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)), "the kept snapshot stays")
            #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent("older")), "nothing else goes either")
            #expect(hosted.localImages().contains(tag), "the kept image stays")
            #expect(FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path), "it stays pending")
        }
        // The same lists without the conflict are a clean-up that runs.
        let sound = HostedApps.CleanUpList(snapshots: ["older"], images: [], keptSnapshots: [hash], keptImages: [tag])
        #expect(!sound.conflicts && sound.isValid)
        try JSONEncoder().encode(sound).write(to: hosted.cleanUpMarker)
        await hosted.anotherRequest()
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)))
        #expect(!FileManager.default.fileExists(atPath: hosted.snapshotsFolder.appendingPathComponent("older").path))
        #expect(hosted.localImages().contains(tag))
    }

    @Test(
        "an empty or malformed clean-up note, or one that names no format or another, deletes nothing and stays",
        arguments: [
            "", "{", "[]", #"{"snapshots": 3}"#, "{}", #"{"other": 1}"#, #"{"snapshots": []}"#,
            #"{"format": 2, "snapshots": [], "images": []}"#, #"{"format": "1"}"#,
            // A name that is no entry of the task's folder: the C library
            // would read the first as `..`, the snapshot root.
            #"{"format": 1, "snapshots": ["..\u0000x"], "images": []}"#,
            #"{"format": 1, "snapshots": ["older", ".\u0000x"], "images": []}"#,
            #"{"format": 1, "snapshots": [".."], "images": []}"#, #"{"format": 1, "snapshots": ["."], "images": []}"#,
            #"{"format": 1, "snapshots": [""], "images": []}"#, #"{"format": 1, "snapshots": ["a/b"], "images": []}"#,
            #"{"format": 1, "snapshots": [], "images": ["tag\u0000x"]}"#,
            #"{"format": 1, "snapshots": [], "images": [], "keptSnapshots": ["a\u0000"]}"#,
        ])
    func malformedNote(text: String) async throws {
        let hosted = try HostedRig()
        let (hash, _) = try await hosted.snapshotAndBuild()
        let images = hosted.localImages()
        // Another task's snapshot, beside this task's folder, and an older
        // one of this task that a note may name.
        let sibling = hosted.snapshotsFolder.deletingLastPathComponent()
            .appendingPathComponent(UUID().contractString + "/theirs/file.txt")
        try write("theirs\n", to: sibling)
        try write("ours\n", to: hosted.snapshotsFolder.appendingPathComponent("older/file.txt"))
        defer { #expect((try? String(contentsOf: sibling, encoding: .utf8)) == "theirs\n", "another task's snapshot stays") }
        defer { #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent("older")), "none is deleted") }
        try FileManager.default.createDirectory(at: hosted.hosted.cleanUpFolder, withIntermediateDirectories: true)
        try write(text, to: hosted.cleanUpMarker)
        #expect(hosted.hosted.pendingCleanUp(hosted.task) == .unreadable)
        await hosted.anotherRequest()
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)))
        #expect(hosted.localImages() == images)
        #expect(FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path), "it stays pending")
    }
}

@Suite("Hosted apps: only the name of one entry names a snapshot (FR-187)")
struct HostedSnapshotNameTests {
    @Test("a name is one entry's: not empty, no path, not the folder or its parent, no NUL")
    func entryNames() {
        for name in ["", ".", "..", "a/b", "/", "..\u{0}x", ".\u{0}", "\u{0}", "a\u{0}b", "../x"] {
            #expect(!WorkSnapshot.isEntryName(name), "\(name.debugDescription)")
        }
        for name in ["a", "...", ".taking-1", "a b", String(repeating: "f", count: 64)] {
            #expect(WorkSnapshot.isEntryName(name), "\(name)")
        }
    }

    @Test("a path with a NUL in it opens no folder")
    func pathWithNUL() throws {
        let rig = try HelperRig(prefix: "hosted-names")
        let cut = URL(fileURLWithPath: rig.support.path + "\u{0}/absent")
        #expect(WorkSnapshot.OpenFolder.open(rig.support) != nil)
        #expect(WorkSnapshot.OpenFolder.open(cut) == nil && WorkSnapshot.OpenFolder.openNotLink(cut) == nil)
        #expect(throws: WorkSnapshot.Failure.notAFolder) {
            try WorkSnapshot(supportFolder: rig.support).take(work: cut, taskID: UUID())
        }
    }

    @Test(
        "removing names with one that is no entry's among them deletes nothing, here or in another task's folder",
        arguments: ["..\u{0}x", ".\u{0}x", "..", ".", "", "mine/file.txt", "mine\u{0}x"])
    func malformedNames(name: String) throws {
        let rig = try HelperRig(prefix: "hosted-names")
        let snapshots = WorkSnapshot(supportFolder: rig.support)
        let task = UUID()
        let sibling = snapshots.folder(taskID: UUID()).appendingPathComponent("theirs/file.txt")
        let mine = snapshots.folder(taskID: task).appendingPathComponent("mine/file.txt")
        try write("theirs\n", to: sibling)
        try write("mine\n", to: mine)
        #expect(snapshots.remove(names: ["mine", name], taskID: task) == ["mine", name], "the whole list is refused")
        #expect((try? String(contentsOf: sibling, encoding: .utf8)) == "theirs\n")
        #expect((try? String(contentsOf: mine, encoding: .utf8)) == "mine\n")
        let held = try #require({ () -> WorkSnapshot.HeldFolder? in
            if case .real(let held) = snapshots.taskFolder(taskID: task) { return held }
            return nil
        }())
        // Nor does any one call beside a descriptor take it.
        held.remove(name)
        #expect(!held.isFolder(name) && held.folder.child(name) == nil && !held.rename("mine", to: name))
        #expect(held.folder.makeFolder(name) == nil && held.folder.folder(name) == nil)
        #expect(snapshots.realLocation(taskID: task, hash: name) == nil)
        #expect(snapshots.currentHash(taskID: task, hash: name) == nil)
        #expect((try? String(contentsOf: sibling, encoding: .utf8)) == "theirs\n")
        #expect((try? String(contentsOf: mine, encoding: .utf8)) == "mine\n")
    }

    @Test("names kept beside a note with one that is none among them are not read as names")
    func malformedKeptNames() async throws {
        let hosted = try HostedRig()
        try FileManager.default.createDirectory(at: hosted.hosted.cleanUpFolder, withIntermediateDirectories: true)
        try write("a\nb\u{0}c\n", to: hosted.hosted.keptNote(hosted.task))
        #expect(hosted.hosted.keptNames(hosted.task) == nil)
        try write("a\nb\n", to: hosted.hosted.keptNote(hosted.task))
        #expect(hosted.hosted.keptNames(hosted.task) == ["a", "b"])
    }
}

@Suite("Hosted apps: nothing is listed or deleted through a link (FR-187)")
struct HostedSnapshotLinkTests {
    /// A folder that is none of the helper's, with a folder and a file in it.
    func unrelated(_ rig: HelperRig) throws -> URL {
        let folder = rig.support.appendingPathComponent("unrelated-\(UUID().uuidString)", isDirectory: true)
        try write("mine\n", to: folder.appendingPathComponent("keep/file.txt"))
        try write("mine too\n", to: folder.appendingPathComponent("top.txt"))
        return folder
    }

    func intact(_ folder: URL) -> Bool {
        (try? String(contentsOf: folder.appendingPathComponent("keep/file.txt"), encoding: .utf8)) == "mine\n"
            && FileManager.default.fileExists(atPath: folder.appendingPathComponent("top.txt").path)
    }

    @Test("a task folder that is a link is not listed, emptied or snapshotted into")
    func linkedTaskFolder() throws {
        let rig = try HelperRig(prefix: "hosted-links")
        let snapshots = WorkSnapshot(supportFolder: rig.support)
        let task = UUID()
        let other = try unrelated(rig)
        try FileManager.default.createDirectory(at: snapshots.root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: snapshots.folder(taskID: task), withDestinationURL: other)
        #expect(snapshots.taskFolder(taskID: task).isUnsafe)
        #expect(snapshots.names(taskID: task) == nil)
        #expect(snapshots.remove(names: ["keep", "top.txt"], taskID: task) == ["keep", "top.txt"])
        snapshots.keepOnly(taskID: task, hash: "none")
        #expect(snapshots.realLocation(taskID: task, hash: "keep") == nil)
        #expect(intact(other))
    }

    @Test("a snapshot root that is a link is not used")
    func linkedRoot() throws {
        let rig = try HelperRig(prefix: "hosted-links")
        let snapshots = WorkSnapshot(supportFolder: rig.support)
        let task = UUID()
        let other = try unrelated(rig)
        try FileManager.default.createDirectory(
            at: other.appendingPathComponent(task.contractString + "/keep"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: snapshots.root, withDestinationURL: other)
        #expect(snapshots.taskFolder(taskID: task).isUnsafe)
        #expect(snapshots.remove(names: ["keep"], taskID: task) == ["keep"])
        #expect(FileManager.default.fileExists(atPath: other.appendingPathComponent(task.contractString + "/keep").path))
    }

    /// A task folder with one read-only snapshot `keep`, and a `WorkSnapshot`
    /// that puts a link to `other` in the task folder's place once it has
    /// opened it: the swap between the check and the deletion.
    func swapped(_ rig: HelperRig, task: UUID, for other: URL) throws -> WorkSnapshot {
        var snapshots = WorkSnapshot(supportFolder: rig.support)
        let folder = snapshots.folder(taskID: task)
        try write("ours\n", to: folder.appendingPathComponent("keep/file.txt"))
        try write("ours\n", to: folder.appendingPathComponent("top.txt"))
        let aside = rig.support.appendingPathComponent("aside-\(UUID().uuidString)", isDirectory: true)
        snapshots.afterOpen = {
            guard (try? FileManager.default.moveItem(at: folder, to: aside)) != nil else { return }
            try? FileManager.default.createSymbolicLink(at: folder, withDestinationURL: other)
        }
        return snapshots
    }

    @Test("a task folder replaced by a link after it was opened: removing its snapshots leaves what the link leads to")
    func swappedBeforeRemove() throws {
        let rig = try HelperRig(prefix: "hosted-links")
        let task = UUID()
        let other = try unrelated(rig)
        let snapshots = try swapped(rig, task: task, for: other)
        #expect(snapshots.remove(names: ["keep", "top.txt"], taskID: task) == [], "the folder it opened is emptied")
        #expect(intact(other))
        #expect(FileManager.default.fileExists(atPath: snapshots.folder(taskID: task).path), "the link is not removed as the folder")
    }

    @Test("a task folder replaced by a link after it was opened: keeping one snapshot and listing leave the link's alone")
    func swappedBeforeKeepOnly() throws {
        let rig = try HelperRig(prefix: "hosted-links")
        let task = UUID()
        let other = try unrelated(rig)
        let snapshots = try swapped(rig, task: task, for: other)
        snapshots.keepOnly(taskID: task, hash: "none")
        #expect(intact(other))
        let second = try HelperRig(prefix: "hosted-links")
        let listed = try swapped(second, task: task, for: try unrelated(second))
        #expect(listed.names(taskID: task) == ["keep", "top.txt"], "the names are the opened folder's, not the link's")
        #expect(listed.names(taskID: task) == nil, "and the link put there is no folder of ours")
    }

    @Test("a task folder replaced by a link while a snapshot is taken: the reviewed copy stays, nothing is made elsewhere")
    func swappedDuringTake() throws {
        let rig = try HelperRig(prefix: "hosted-links")
        let task = UUID()
        let other = try unrelated(rig)
        let work = rig.support.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
        try write("<p>hi</p>\n", to: work.appendingPathComponent("site/index.html"))
        try write("#!/bin/sh\n", to: work.appendingPathComponent("run.sh"))
        var snapshots = WorkSnapshot(supportFolder: rig.support)
        let reviewed = try snapshots.take(work: work, taskID: task)
        #expect(reviewed.fresh)
        let folder = snapshots.folder(taskID: task)
        let aside = rig.support.appendingPathComponent("aside-\(UUID().uuidString)", isDirectory: true)
        snapshots.afterOpen = {
            guard (try? FileManager.default.moveItem(at: folder, to: aside)) != nil else { return }
            try? FileManager.default.createSymbolicLink(at: folder, withDestinationURL: other)
        }
        // The same work submitted again, then changed work: neither take
        // answers a path that no longer leads to the folder it worked in.
        #expect(throws: WorkSnapshot.Failure.copyFailed) { try snapshots.take(work: work, taskID: task) }
        let kept = aside.appendingPathComponent(reviewed.hash)
        #expect(try WorkSnapshot.hash(kept) == reviewed.hash, "the reviewed copy is where it was, whole")
        #expect(intact(other))
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.path).sorted() == ["keep", "top.txt"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: aside.path) == [reviewed.hash], "no copy is left half-made")

        let second = try HelperRig(prefix: "hosted-links")
        var changed = WorkSnapshot(supportFolder: second.support)
        let first = try changed.take(work: work, taskID: task)
        let secondOther = try unrelated(second)
        let secondFolder = changed.folder(taskID: task)
        let secondAside = second.support.appendingPathComponent("aside", isDirectory: true)
        changed.afterOpen = {
            guard (try? FileManager.default.moveItem(at: secondFolder, to: secondAside)) != nil else { return }
            try? FileManager.default.createSymbolicLink(at: secondFolder, withDestinationURL: secondOther)
        }
        try write("<p>changed</p>\n", to: work.appendingPathComponent("site/index.html"))
        #expect(throws: WorkSnapshot.Failure.copyFailed) { try changed.take(work: work, taskID: task) }
        #expect(try WorkSnapshot.hash(secondAside.appendingPathComponent(first.hash)) == first.hash)
        #expect(try FileManager.default.contentsOfDirectory(atPath: secondAside.path) == [first.hash])
        #expect(try FileManager.default.contentsOfDirectory(atPath: secondOther.path).sorted() == ["keep", "top.txt"])
    }

    @Test(
        "a copy replaced after it was hashed is not published as the snapshot",
        arguments: ["folder", "link"])
    func replacedAfterHash(with kind: String) throws {
        let rig = try HelperRig(prefix: "hosted-links")
        let task = UUID()
        let other = try unrelated(rig)
        let work = rig.support.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
        try write("<p>hi</p>\n", to: work.appendingPathComponent("index.html"))
        var snapshots = WorkSnapshot(supportFolder: rig.support)
        let folder = snapshots.folder(taskID: task)
        // Set aside in the same folder: a read-only folder can be renamed
        // there, and not moved to another.
        let aside = folder.appendingPathComponent("aside", isDirectory: true)
        let swapped = Locked(false)
        snapshots.afterHash = { staging in
            let staged = folder.appendingPathComponent(staging)
            swapped.value = (try? FileManager.default.moveItem(at: staged, to: aside)) != nil
            if kind == "link" {
                try? FileManager.default.createSymbolicLink(at: staged, withDestinationURL: other)
            } else {
                try? write("<p>other</p>\n", to: staged.appendingPathComponent("index.html"))
            }
        }
        #expect(throws: WorkSnapshot.Failure.copyFailed) { try snapshots.take(work: work, taskID: task) }
        #expect(swapped.value, "the copy was replaced")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let replacement = folder.appendingPathComponent(try #require(names.first { $0.hasPrefix(".taking-") }))
        if kind == "folder" {
            #expect(try String(contentsOf: replacement.appendingPathComponent("index.html"), encoding: .utf8) == "<p>other</p>\n")
        }
        #expect(names.count == 2 && names.contains("aside"))
        WorkSnapshot.remove(replacement)
        #expect(intact(other))
        WorkSnapshot.remove(aside)
        // The same with a snapshot of the same bytes already there: it is
        // the one answered, and it stays.
        snapshots.afterHash = nil
        let taken = try snapshots.take(work: work, taskID: task)
        snapshots.afterHash = { staging in
            try? write("<p>other</p>\n", to: folder.appendingPathComponent(staging + "-more/index.html"))
        }
        let again = try snapshots.take(work: work, taskID: task)
        #expect(again.hash == taken.hash && !again.fresh)
        #expect(try WorkSnapshot.hash(again.path) == taken.hash)
    }

    @Test("unchanged work repairs a damaged cached snapshot while preserving the old directory")
    func damagedSnapshotRecovered() throws {
        let folder = try TemporaryFolder(prefix: "damaged-snapshot")
        let work = folder.url.appendingPathComponent("work")
        try write("original", to: work.appendingPathComponent("index.html"))
        let task = UUID()
        let snapshots = WorkSnapshot(supportFolder: folder.url)
        let first = try snapshots.take(work: work, taskID: task)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: first.path.path)
        try write("damaged", to: first.path.appendingPathComponent("unexpected.txt"))
        let damagedHash = try WorkSnapshot.hash(first.path)
        #expect(damagedHash != first.hash)
        let repaired = try snapshots.take(work: work, taskID: task)
        #expect(repaired.hash == first.hash && repaired.path == first.path)
        #expect(!repaired.fresh, "a refused submission must leave the earlier recorded path usable")
        #expect(try WorkSnapshot.hash(repaired.path) == first.hash)
        let others = try #require(snapshots.names(taskID: task)).filter { $0 != first.hash }
        #expect(others.count == 1)
        let displaced = snapshots.folder(taskID: task).appendingPathComponent(try #require(others.first))
        #expect(try WorkSnapshot.hash(displaced) == damagedHash)
    }

    @Test("a snapshot folder replaced by a link while it is removed is not followed")
    func swappedInside() throws {
        let rig = try HelperRig(prefix: "hosted-links")
        var snapshots = WorkSnapshot(supportFolder: rig.support)
        let task = UUID()
        let other = try unrelated(rig)
        let folder = snapshots.folder(taskID: task)
        try write("ours\n", to: folder.appendingPathComponent("snap/inner/file.txt"))
        let snap = folder.appendingPathComponent("snap")
        snapshots.afterOpen = {
            try? FileManager.default.removeItem(at: snap)
            try? FileManager.default.createSymbolicLink(at: snap, withDestinationURL: other)
        }
        #expect(snapshots.remove(names: ["snap"], taskID: task) == [])
        #expect(intact(other))
    }

    @Test("a link among a task's snapshots is unlinked, and what it leads to stays")
    func linkedEntry() throws {
        let rig = try HelperRig(prefix: "hosted-links")
        let snapshots = WorkSnapshot(supportFolder: rig.support)
        let task = UUID()
        let other = try unrelated(rig)
        let folder = snapshots.folder(taskID: task)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("linked"), withDestinationURL: other)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: other.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: other.path) }
        #expect(snapshots.remove(names: ["linked"], taskID: task) == [])
        #expect(intact(other))
        let mode = try FileManager.default.attributesOfItem(atPath: other.path)[.posixPermissions] as? Int
        #expect(mode == 0o500, "its permissions are not touched either")
    }

    @Test("Remove app and its clean-up leave a folder reached through a link in place of the task's snapshots")
    func removeAppThroughALink() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        let other = try unrelated(hosted.rig)
        // The task's snapshots are swapped for a link to that folder.
        let folder = hosted.snapshotsFolder
        let aside = folder.deletingLastPathComponent().appendingPathComponent("aside-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: folder, to: aside)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: other)
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .app))?.outcome == .finished)
        await hosted.anotherRequest()
        #expect(intact(other), "nothing behind the link is removed")
        #expect(FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path), "the clean-up stays pending")
        // A snapshot or a build of the task does not go through it either.
        #expect(!(await hosted.hosted.perform(hosted.request(.snapshotWork))))
        #expect(intact(other))
        #expect((try FileManager.default.contentsOfDirectory(atPath: other.path)).sorted() == ["keep", "top.txt"])
    }
}
