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
    #if LEVERAGE_NATIVE_CANDIDATE
    @Test("a new native workspace offers the beta's; an unfinished import resumes or is parked whole for the beta to reopen")
    func betaImportChoice() async throws {
        let folder = try TemporaryFolder(prefix: "native beta import")
        defer { folder.remove() }
        let program = folder.path("workspace")
        // The stand-in runtime creates its workspace and stops at once.
        try "#!/bin/sh\nmkdir -p \"$1\"\nexit 1\n".write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        let beta = folder.path("Library/Application Support/leverage")
        try FileManager.default.createDirectory(at: beta.appendingPathComponent("server"), withIntermediateDirectories: true)
        try Data("services: {}".utf8).write(to: beta.appendingPathComponent("server/compose.yaml"))
        try Data("POSTGRES_PASSWORD=fixture\n".utf8).write(to: beta.appendingPathComponent("server/.env"))
        let prompts = ImportPrompts()
        func start(_ support: URL) async throws -> ServerState {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            return await ManagedGuestServer(support: support, executable: program, buildID: Self.releaseID,
                log: Log(component: "test", write: { _ in }), betaImport: BetaImportPrompts(
                    legacySupport: beta, home: folder.url, choose: prompts.choose, resume: prompts.resume, report: prompts.report,
                    dockerFolders: [folder.path("no-docker")])).start()
        }
        let failed = ServerState.failed(reason: "The workspace could not start.")

        let fresh = folder.path("fresh")
        await prompts.set(choice: nil, resume: true)
        #expect(try await start(fresh) == failed)
        #expect(await prompts.asked == ["choose"])
        #expect(!FileManager.default.fileExists(atPath: fresh.appendingPathComponent("runtime-import").path))
        // Once the native workspace exists, the beta is not offered again.
        #expect(try await start(fresh) == failed)
        #expect(await prompts.asked == ["choose"])

        let moved = folder.path("moved")
        await prompts.set(choice: beta, resume: true)
        #expect(try await start(moved) == failed)
        let selected = try #require(try InstalledBetaImport.existing(support: moved))
        #expect(selected.source == (try InstalledBetaImport.physical(beta)))
        #expect(await prompts.reports.count == 1)
        // Resuming leaves the import in place; reopening the beta parks it whole.
        #expect(try await start(moved) == failed)
        #expect(await prompts.asked == ["choose", "choose", "resume"])
        #expect(try InstalledBetaImport.existing(support: moved) != nil)
        await prompts.set(choice: beta, resume: false)
        #expect(try await start(moved) == failed)
        #expect(try InstalledBetaImport.existing(support: moved) == nil)
        let parked = try FileManager.default.contentsOfDirectory(atPath: moved.path).filter { $0.hasPrefix("abandoned-") }
        #expect(parked.count == 1)
        let kept = moved.appendingPathComponent(try #require(parked.first))
        #expect(FileManager.default.fileExists(atPath: kept.appendingPathComponent("native").path))
        #expect(FileManager.default.fileExists(atPath: kept.appendingPathComponent("runtime-import/source").path))
        #expect(await prompts.reports.last?.contains("ready to reopen") == true)
        // Parked, the beta is offered again, and so is a new workspace.
        await prompts.set(choice: nil, resume: true)
        #expect(try await start(moved) == failed)
        #expect(await prompts.asked.last == "choose")
        #expect(try InstalledBetaImport.existing(support: moved) == nil)
    }
    #endif
}
#endif

#if LEVERAGE_MANAGED_CANDIDATE && LEVERAGE_NATIVE_CANDIDATE && os(macOS)
/// The owner's answers to the import dialogs, and what was shown.
@MainActor
private final class ImportPrompts {
    private(set) var asked = [String]()
    private(set) var reports = [String]()
    private var choice: URL?
    private var resuming = true

    nonisolated init() {}

    func set(choice: URL?, resume: Bool) {
        self.choice = choice
        resuming = resume
    }

    func choose(_ standard: URL) throws -> URL? {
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
