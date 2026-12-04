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
        hosted.hosted.spare(taskID: hosted.task, images: [tag])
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

    @Test("a clean-up note that cannot be read is neither begun anew nor dropped, and spares what is made meanwhile")
    func unreadableNote() async throws {
        let hosted = try HostedRig()
        let (hash, digest) = try await hosted.snapshotAndBuild()
        // A folder where the note goes: it is there, and cannot be read.
        try FileManager.default.createDirectory(at: hosted.cleanUpMarker, withIntermediateDirectories: true)
        #expect(hosted.hosted.pendingCleanUp(hosted.task) == .unreadable)
        hosted.hosted.spare(
            taskID: hosted.task, snapshots: [hash], images: [DockerTool.localTag(taskID: hosted.task, digest: digest)])
        await hosted.anotherRequest()
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)), "nothing is taken")
        #expect(FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path))
        // The note can be read again: it lists what the removed app had.
        try FileManager.default.removeItem(at: hosted.cleanUpMarker)
        let tag = DockerTool.localTag(taskID: hosted.task, digest: digest)
        try JSONEncoder().encode(HostedApps.CleanUpList(snapshots: [hash, "older"], images: [tag]))
            .write(to: hosted.cleanUpMarker)
        try FileManager.default.createDirectory(
            at: hosted.snapshotsFolder.appendingPathComponent("older"), withIntermediateDirectories: true)
        await hosted.anotherRequest()
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder.appendingPathComponent(hash)), "spared meanwhile")
        #expect(!FileManager.default.fileExists(atPath: hosted.snapshotsFolder.appendingPathComponent("older").path))
        #expect(hosted.localImages().contains(tag))
        #expect(!FileManager.default.fileExists(atPath: hosted.cleanUpMarker.path))
    }
}
