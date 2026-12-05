#if (LEVERAGE_MANAGED_CANDIDATE || LEVERAGE_PUBLIC_RELEASE) && os(macOS)
import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageAppServices

/// The candidate's workspace process, played by a script that records its
/// disk and mode and then fails, so that no workspace starts.
@Suite("Managed guest server")
struct ManagedGuestServerTests {
    private static let releaseID = "f53ee094-b71d-4216-9dd8-d365d1dc83e5"

    @Test("a managed workspace belongs to its first build; the native runtime keeps its own build record")
    func workspaceBuildRecord() async throws {
        let folder = try TemporaryFolder(prefix: "managed build record")
        defer { folder.remove() }
        let calls = folder.path("calls")
        let program = folder.path("workspace")
        // The stand-in workspace records its disk and mode, then fails.
        try "#!/bin/sh\necho \"$1 $6\" >> \"$(dirname \"$0\")/calls\"\nexit 1\n"
            .write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        let other = UUID().uuidString.lowercased()
        func start(_ support: URL, _ name: String = "guest", binds: Bool = true, build: String) async throws -> ServerState {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            return await ManagedGuestServer(support: support, executable: program, buildID: build,
                log: Log(component: "test", write: { _ in }), workspaceDirectoryName: name, bindsWorkspaceToBuild: binds).start()
        }
        func recorded() -> [String] {
            ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        let failed = ServerState.failed(reason: "The workspace could not start.")

        let managed = folder.path("managed")
        #expect(try await start(managed, build: Self.releaseID) == failed)
        #expect(try String(contentsOf: managed.appendingPathComponent("guest-build"), encoding: .utf8) == Self.releaseID)
        #expect(recorded() == [managed.appendingPathComponent("guest").path + " seed"])
        try FileManager.default.createDirectory(at: managed.appendingPathComponent("guest"), withIntermediateDirectories: true)
        #expect(try await start(managed, build: other) == failed)
        let unrecorded = folder.path("unrecorded")
        try FileManager.default.createDirectory(at: unrecorded.appendingPathComponent("guest"), withIntermediateDirectories: true)
        #expect(try await start(unrecorded, build: Self.releaseID) == failed)
        #expect(recorded().count == 1)

        let native = folder.path("native")
        try FileManager.default.createDirectory(at: native.appendingPathComponent("native"), withIntermediateDirectories: true)
        #expect(try await start(native, "native", binds: false, build: other) == failed)
        #expect(recorded().last == native.appendingPathComponent("native").path + " reopen")
        #expect(!FileManager.default.fileExists(atPath: native.appendingPathComponent("native-build").path))
    }
    #if LEVERAGE_PUBLIC_RELEASE
    @Test("the shared support folder offers the beta's workspace over an unused native one; an unfinished import resumes or is parked")
    func betaImportChoice() async throws {
        let folder = try TemporaryFolder(prefix: "native beta import")
        defer { folder.remove() }
        let fm = FileManager.default
        let program = folder.path("workspace")
        // The stand-in runtime creates its workspace and stops at once.
        try "#!/bin/sh\nmkdir -p \"$1\"\nexit 1\n".write(to: program, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        let prompts = ImportPrompts()
        /// The Docker beta's own support folder, which the public app shares.
        func beta(_ name: String) throws -> URL {
            let support = folder.path(name + "/Library/Application Support/leverage")
            try fm.createDirectory(at: support.appendingPathComponent("server"), withIntermediateDirectories: true)
            try Data("services: {}".utf8).write(to: support.appendingPathComponent("server/compose.yaml"))
            try Data("POSTGRES_PASSWORD=fixture\n".utf8).write(to: support.appendingPathComponent("server/.env"))
            return support
        }
        func start(_ support: URL) async throws -> ServerState {
            await ManagedGuestServer(support: support, executable: program, buildID: Self.releaseID,
                log: Log(component: "test", write: { _ in }), betaImport: BetaImportPrompts(
                    home: folder.url, choose: prompts.choose, resume: prompts.resume, report: prompts.report,
                    dockerFolders: [folder.path("no-docker")])).start()
        }
        func parked(_ support: URL) throws -> [String] {
            try fm.contentsOfDirectory(atPath: support.path).filter { $0.hasPrefix("abandoned-") }
        }
        let failed = ServerState.failed(reason: "The workspace could not start.")

        // A new workspace: the beta is not offered again.
        let fresh = try beta("fresh")
        await prompts.set(choice: false, resume: true)
        #expect(try await start(fresh) == failed)
        #expect(await prompts.asked == ["choose"])
        #expect(InstalledBetaImport.regular(fresh.appendingPathComponent(InstalledBetaImport.declinedMarker)))
        #expect(try await start(fresh) == failed)
        #expect(await prompts.asked == ["choose"])
        #expect(try InstalledBetaImport.existing(support: fresh) == nil)

        // A native workspace that exists but holds nothing is still offered.
        let moved = try beta("moved")
        try fm.createDirectory(at: moved.appendingPathComponent("native"), withIntermediateDirectories: true)
        await prompts.set(choice: true, resume: true)
        #expect(try await start(moved) == failed)
        #expect(try InstalledBetaImport.existing(support: moved)?.source == (try InstalledBetaImport.physical(moved)))
        #expect(await prompts.reports.count == 1)
        // Resuming leaves the import in place; Reopen Beta parks it with the unused workspace.
        #expect(try await start(moved) == failed)
        #expect(await prompts.asked == ["choose", "choose", "resume"])
        #expect(try InstalledBetaImport.existing(support: moved) != nil)
        await prompts.set(choice: true, resume: false)
        #expect(try await start(moved) == failed)
        #expect(try InstalledBetaImport.existing(support: moved) == nil)
        let kept = moved.appendingPathComponent(try #require(try parked(moved).first))
        #expect(try fm.contentsOfDirectory(atPath: kept.path).sorted() == ["native", "runtime-import"])
        #expect(try Data(contentsOf: moved.appendingPathComponent("server/.env")) == Data("POSTGRES_PASSWORD=fixture\n".utf8))
        #expect(await prompts.reports.last?.contains("ready to reopen") == true)
        // Parked, the beta is offered again.
        await prompts.set(choice: false, resume: true)
        #expect(try await start(moved) == failed)
        #expect(await prompts.asked.last == "choose")

        // A native workspace with data is never offered the beta.
        let used = try beta("used")
        try fm.createDirectory(at: used.appendingPathComponent("native"), withIntermediateDirectories: true)
        try Data().write(to: used.appendingPathComponent("native/" + InstalledBetaImport.populatedMarker))
        let asked = await prompts.asked.count
        #expect(try await start(used) == failed)
        #expect(await prompts.asked.count == asked)
        // If the runtime found data only once the import began, the record is
        // parked without asking and the workspace stays.
        _ = try InstalledBetaImport.select(support: used)
        #expect(try await start(used) == failed)
        #expect(await prompts.asked.count == asked)
        #expect(try InstalledBetaImport.existing(support: used) == nil)
        #expect(InstalledBetaImport.regular(used.appendingPathComponent("native/" + InstalledBetaImport.populatedMarker)))
        let record = used.appendingPathComponent(try #require(try parked(used).first))
        #expect(try fm.contentsOfDirectory(atPath: record.path) == ["runtime-import"])
    }
    #endif
}
#endif

#if LEVERAGE_PUBLIC_RELEASE && os(macOS)
/// The owner's answers to the import dialogs, and what was shown.
@MainActor
private final class ImportPrompts {
    private(set) var asked = [String]()
    private(set) var reports = [String]()
    private var choice = false
    private var resuming = true

    nonisolated init() {}

    func set(choice: Bool, resume: Bool) {
        self.choice = choice
        resuming = resume
    }

    func choose() throws -> Bool {
        asked.append("choose")
        return choice
    }

    func resume() throws -> Bool {
        asked.append("resume")
        return resuming
    }

    func report(_ reason: String) { reports.append(reason) }
}
#endif
