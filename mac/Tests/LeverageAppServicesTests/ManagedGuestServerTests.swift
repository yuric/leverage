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

    @Test("a start removes the control folders of earlier starts, which a killed app leaves behind")
    func staleControlFolders() async throws {
        let folder = try TemporaryFolder(prefix: "managed control folders")
        defer { folder.remove() }
        let fm = FileManager.default
        let program = folder.path("workspace")
        // The stand-in records the control folder it was given, then fails.
        try "#!/bin/sh\necho \"$5\" >> \"$(dirname \"$0\")/calls\"\nexit 1\n"
            .write(to: program, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        let support = folder.path("support")
        let stale = support.appendingPathComponent("boot-" + UUID().uuidString)
        try fm.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data("http://127.0.0.1:47130".utf8).write(to: stale.appendingPathComponent("endpoint"))
        let unrelated = support.appendingPathComponent("boot-notes")
        try Data().write(to: unrelated)

        let state = await ManagedGuestServer(support: support, executable: program, buildID: Self.releaseID,
            log: Log(component: "test", write: { _ in }), workspaceDirectoryName: "native", bindsWorkspaceToBuild: false).start()

        #expect(state == .failed(reason: "The workspace could not start."))
        let given = try String(contentsOf: folder.path("calls"), encoding: .utf8).trimmingCharacters(in: .newlines)
        #expect(given.hasPrefix(support.appendingPathComponent("boot-").path) && given != stale.path)
        #expect(!fm.fileExists(atPath: stale.path))
        #expect(try fm.contentsOfDirectory(atPath: support.path).filter { $0.hasPrefix("boot-") } == ["boot-notes"])
    }

    /// A start that fails stops its workspace process, often after it ended
    /// on its own, and from another thread than the one that started it.
    /// waitUntilExit() then never returned within a few dozen rounds.
    @Test("stopping returns once the workspace process has ended, from whichever thread")
    func stopAfterTheProcessEnded() async throws {
        actor Ended {
            private(set) var value = false
            func set() { value = true }
        }
        for _ in 0..<200 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            try process.run()
            while process.isRunning { try await Task.sleep(for: .milliseconds(1)) }
            let ended = Ended()
            Task.detached { await ManagedGuestServer.ended(process); await ended.set() }
            var waited = 0
            while !(await ended.value), waited < 500 {
                try await Task.sleep(for: .milliseconds(10))
                waited += 1
            }
            guard await ended.value else {
                Issue.record("Stopping still waits for a process that has ended.")
                return
            }
        }
    }
    #if LEVERAGE_PUBLIC_RELEASE
    @Test("the shared support folder offers the beta's workspace over an unused native one; an unfinished import resumes or is parked")
    func betaImportChoice() async throws {
        let harness = try ImportHarness(build: Self.releaseID)
        defer { harness.remove() }
        let fm = FileManager.default
        let prompts = harness.prompts
        let failed = ImportHarness.failed

        // A new workspace: the beta is not offered again.
        let fresh = try harness.beta("fresh")
        await prompts.set(choice: false, resume: .finish)
        #expect(try await harness.start(fresh) == failed)
        #expect(await prompts.asked == ["choose"])
        #expect(InstalledBetaImport.regular(fresh.appendingPathComponent(InstalledBetaImport.declinedMarker)))
        #expect(try await harness.start(fresh) == failed)
        #expect(await prompts.asked == ["choose"])
        #expect(try InstalledBetaImport.existing(support: fresh) == nil)

        // A native workspace that exists but holds nothing is still offered.
        let moved = try harness.beta("moved")
        try fm.createDirectory(at: moved.appendingPathComponent("native"), withIntermediateDirectories: true)
        await prompts.set(choice: true, resume: .finish)
        #expect(try await harness.start(moved) == failed)
        #expect(try InstalledBetaImport.existing(support: moved)?.source == (try InstalledBetaImport.physical(moved)))
        #expect(await prompts.reports.count == 1)
        // Resuming leaves the import in place; Reopen Beta parks it with the
        // workspace the runtime cleared for it.
        #expect(try await harness.start(moved) == failed)
        #expect(await prompts.asked == ["choose", "choose", "resume"])
        #expect(try InstalledBetaImport.existing(support: moved) != nil)
        await prompts.set(choice: true, resume: .reopenBeta)
        #expect(try await harness.start(moved) == failed)
        #expect(try InstalledBetaImport.existing(support: moved) == nil)
        #expect(try harness.parked(moved) == ["native", "runtime-import"])
        #expect(harness.betaIsAsItWas(moved))
        #expect(await prompts.reports.last?.contains("ready to reopen") == true)
        // Parked, the beta is offered again.
        await prompts.set(choice: false, resume: .finish)
        #expect(try await harness.start(moved) == failed)
        #expect(await prompts.asked.last == "choose")

        // A native workspace with data is never offered the beta.
        let used = try harness.beta("used")
        try fm.createDirectory(at: used.appendingPathComponent("native"), withIntermediateDirectories: true)
        try Data().write(to: used.appendingPathComponent("native/" + InstalledBetaImport.populatedMarker))
        let asked = await prompts.asked.count
        #expect(try await harness.start(used) == failed)
        #expect(await prompts.asked.count == asked)
        // If the runtime found data only once the import began, the record is
        // parked without asking and the workspace stays.
        _ = try InstalledBetaImport.select(support: used)
        #expect(try await harness.start(used) == failed)
        #expect(await prompts.asked.count == asked)
        #expect(try InstalledBetaImport.existing(support: used) == nil)
        #expect(InstalledBetaImport.regular(used.appendingPathComponent("native/" + InstalledBetaImport.populatedMarker)))
        #expect(try harness.parked(used) == ["runtime-import"])
    }

    @Test("a native workspace with data but no marker, as earlier builds leave it, is never parked or reopened empty")
    func unmarkedWorkspaceWithData() async throws {
        let harness = try ImportHarness(build: Self.releaseID)
        defer { harness.remove() }
        let prompts = harness.prompts
        let support = try harness.beta("earlier build")
        let native = support.appendingPathComponent("native")
        let data = try harness.earlierBuildWorkspace(native)

        // The review's case: no Docker, and the runtime stops before it reads the database.
        try harness.runtimeStopsEarly(true)
        await prompts.set(choice: true, resume: .reopenBeta)
        #expect(try await harness.start(support) == ImportHarness.failed)
        #expect(await prompts.asked == ["choose"])
        #expect(await prompts.reports.last?.contains("stopped before the import finished") == true)
        // Reopen Beta parks the import alone: the runtime never cleared this workspace.
        #expect(try await harness.start(support) == ImportHarness.failed)
        #expect(await prompts.asked == ["choose", "resume"])
        #expect(try harness.parked(support) == ["runtime-import"])
        #expect(try data.allSatisfy { try Data(contentsOf: $0) == Data($0.lastPathComponent.utf8) })
        #expect(harness.betaIsAsItWas(support))

        // Offered again, the runtime reads the database: it refuses, nothing is
        // exported, and the next start opens the workspace without asking.
        try harness.runtimeStopsEarly(false)
        await prompts.set(choice: true, resume: .finish)
        #expect(try await harness.start(support) == ImportHarness.failed)
        #expect(await prompts.asked == ["choose", "resume", "choose"])
        #expect(await prompts.reports.last == InstalledBetaImport.runtimeFailure("populated"))
        #expect(try await harness.start(support) == ImportHarness.failed)
        #expect(await prompts.asked.count == 3)
        #expect(harness.calls().last == native.path + " reopen")
        #expect(try data.allSatisfy { try Data(contentsOf: $0) == Data($0.lastPathComponent.utf8) })
        #expect(try InstalledBetaImport.existing(support: support) == nil)
        #expect(!InstalledBetaImport.offerable(support: support, workspace: native))
        #expect(harness.betaIsAsItWas(support))
    }

    @Test("a native start and this build's release checks write nothing under server/, where the beta keeps its own release record")
    func nativeStartLeavesTheBetaServerFolder() async throws {
        let harness = try ImportHarness(build: Self.releaseID)
        defer { harness.remove() }
        let fm = FileManager.default
        // Without a beta, nothing makes a server folder.
        let alone = harness.folder.path("alone/Library/Application Support/leverage")
        try fm.createDirectory(at: alone, withIntermediateDirectories: true)
        #expect(await BetaServerFolder.checkRelease(alone, build: Self.releaseID) == .allowed)
        #expect(try await harness.start(alone) == ImportHarness.failed)
        #expect(!fm.fileExists(atPath: alone.appendingPathComponent("server").path))

        // Beside the beta, through Start New Workspace and a later start, its
        // folder stays byte for byte as the beta app left it.
        let support = try harness.beta("beside the beta")
        let before = try BetaServerFolder.contents(support)
        await harness.prompts.set(choice: false, resume: .finish)
        for _ in 0..<2 {
            #expect(await BetaServerFolder.checkRelease(support, build: Self.releaseID) == .allowed)
            #expect(try await harness.start(support) == ImportHarness.failed)
        }
        #expect(try BetaServerFolder.contents(support) == before)
        #expect(try Data(contentsOf: support.appendingPathComponent("server/release-status/status.json")) == BetaServerFolder.releaseRecord)

        // The runtime reads the record this build's checks wrote, in its own folder.
        let own = [alone, support, support].map { $0.appendingPathComponent("native-release-status").path }
        #expect(harness.permits() == own)
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf: support.appendingPathComponent("native-release-status/status.json")))
        #expect((record as? [String: Any])?["build_id"] as? String == Self.releaseID)
    }

    @Test("Reopen Beta after a native start leaves the beta's server folder byte for byte, so its API reads its own release record")
    func reopenBetaKeepsTheBetaReleaseRecord() async throws {
        let harness = try ImportHarness(build: Self.releaseID)
        defer { harness.remove() }
        let prompts = harness.prompts
        let support = try harness.beta("reopen")
        let before = try BetaServerFolder.contents(support)

        // Move: the runtime clears the new workspace for the import, then Docker is missing.
        await prompts.set(choice: true, resume: .reopenBeta)
        #expect(await BetaServerFolder.checkRelease(support, build: Self.releaseID) == .allowed)
        #expect(try await harness.start(support) == ImportHarness.failed)
        #expect(try InstalledBetaImport.existing(support: support) != nil)
        // Reopen Beta.
        #expect(await BetaServerFolder.checkRelease(support, build: Self.releaseID) == .allowed)
        #expect(try await harness.start(support) == ImportHarness.failed)
        #expect(await prompts.asked == ["choose", "resume"])
        #expect(await prompts.reports.last?.contains("ready to reopen") == true)
        #expect(try InstalledBetaImport.existing(support: support) == nil)
        #expect(try BetaServerFolder.contents(support) == before)
    }

    @Test("without Docker, Start New Workspace in the resume dialog leaves the beta as it was and opens a workspace in the same start")
    func startNewWorkspaceWithoutDocker() async throws {
        let harness = try ImportHarness(build: Self.releaseID)
        defer { harness.remove() }
        let prompts = harness.prompts
        let support = try harness.beta("no docker")
        let native = support.appendingPathComponent("native").path

        // Cancel decides later: nothing changes and the reason is shown.
        await prompts.set(choice: nil, resume: nil)
        #expect(try await harness.start(support) == ImportHarness.failed)
        #expect(await prompts.reports.last?.hasPrefix("Nothing was changed.") == true)
        #expect(try InstalledBetaImport.existing(support: support) == nil)
        #expect(!FileManager.default.fileExists(atPath: support.appendingPathComponent(InstalledBetaImport.declinedMarker).path))

        // Move: the runtime clears the new workspace for the import, then Docker is missing.
        await prompts.set(choice: true, resume: nil)
        #expect(try await harness.start(support) == ImportHarness.failed)
        #expect(await prompts.reports.last?.hasPrefix("Docker Desktop is needed") == true)
        #expect(try InstalledBetaImport.existing(support: support) != nil)
        // Cancel in the resume dialog keeps the import.
        #expect(try await harness.start(support) == ImportHarness.failed)
        #expect(await prompts.reports.last?.hasPrefix("Nothing was changed.") == true)
        #expect(try InstalledBetaImport.existing(support: support) != nil)

        // The way out, in one start: the import is parked with the workspace the
        // runtime cleared for it, and a new workspace starts.
        await prompts.set(choice: true, resume: .startNew)
        let reports = await prompts.reports.count
        #expect(try await harness.start(support) == ImportHarness.failed)
        #expect(await prompts.asked == ["choose", "choose", "resume", "resume"])
        #expect(harness.calls().last == native + " seed")
        #expect(await prompts.reports.count == reports)
        #expect(try InstalledBetaImport.existing(support: support) == nil)
        #expect(try harness.parked(support) == ["native", "runtime-import"])
        #expect(InstalledBetaImport.regular(support.appendingPathComponent(InstalledBetaImport.declinedMarker)))
        #expect(harness.betaIsAsItWas(support))
        // The beta is not offered again.
        #expect(try await harness.start(support) == ImportHarness.failed)
        #expect(await prompts.asked.count == 4)
        #expect(harness.calls().last == native + " reopen")
    }
    #endif
}
#endif

#if LEVERAGE_PUBLIC_RELEASE && os(macOS)
/// The owner's answers to the import dialogs, and what was shown. nil is Cancel.
@MainActor
private final class ImportPrompts {
    private(set) var asked = [String]()
    private(set) var reports = [String]()
    private var choice: Bool? = false
    private var resuming: BetaImportResume? = .finish

    nonisolated init() {}

    func set(choice: Bool?, resume: BetaImportResume?) {
        self.choice = choice
        resuming = resume
    }

    func choose() -> Bool? {
        asked.append("choose")
        return choice
    }

    func resume() -> BetaImportResume? {
        asked.append("resume")
        return resuming
    }

    func report(_ reason: String) { reports.append(reason) }
}

/// Docker beta support folders that the public app shares, and a stand-in
/// native runtime playing runtime.rb's side of an import. It records each
/// start's workspace and mode. Over a database with data (a `fixture-data`
/// file stands for its rows) it marks the workspace and names `populated`;
/// otherwise it clears it and publishes its profile. Then it stops, unless
/// told to stop before it reads the database at all.
private struct ImportHarness {
    static let failed = ServerState.failed(reason: "The workspace could not start.")
    static let settings = Data("POSTGRES_PASSWORD=fixture\n".utf8)
    let folder: TemporaryFolder
    let program: URL
    let build: String
    let prompts = ImportPrompts()

    init(build: String) throws {
        folder = try TemporaryFolder(prefix: "native beta import")
        program = folder.path("workspace")
        self.build = build
        let profile = #"{"version":1,"schema":"\#(ImportDestination.schema(of: ["20261201000000"]))","#
            + #""migrations":["20261201000000"],"system_identifier":"7","database":"leverage_production","build":"\#(build)"}"#
        try """
            #!/bin/sh
            mkdir -p "$1"
            here=$(dirname "$0")
            echo "$1 $6" >> "$here/calls"
            echo "$2" >> "$here/permits"
            import="$(dirname "$1")/runtime-import"
            if [ -d "$import" ] && [ ! -f "$import/reply/enabled" ] && [ ! -f "$here/stops-early" ]; then
              if [ -f "$1/fixture-data" ]; then
                : > "$1/populated"
                echo populated > "$import/reply/failed"
              else
                echo '\(profile)' > "$import/reply/target.json"
              fi
            fi
            exit 1

            """.write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
    }

    func remove() { folder.remove() }

    /// The Docker beta's own support folder, which the public app shares.
    func beta(_ name: String) throws -> URL {
        let support = folder.path(name + "/Library/Application Support/leverage")
        try FileManager.default.createDirectory(at: support.appendingPathComponent("server"), withIntermediateDirectories: true)
        try Data("services: {}".utf8).write(to: support.appendingPathComponent("server/compose.yaml"))
        try Self.settings.write(to: support.appendingPathComponent("server/.env"))
        try BetaServerFolder.writeReleaseRecord(support)
        return support
    }

    /// A native workspace with data, left by a build that never wrote the
    /// `populated` marker: its cluster, its credentials and its rows.
    func earlierBuildWorkspace(_ native: URL) throws -> [URL] {
        let files = ["postgres/PG_VERSION", "database-secrets.json", "fixture-data"].map { native.appendingPathComponent($0) }
        for file in files {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(file.lastPathComponent.utf8).write(to: file)
        }
        return files
    }

    func runtimeStopsEarly(_ stops: Bool) throws {
        let flag = folder.path("stops-early")
        if stops { try Data().write(to: flag) } else { try FileManager.default.removeItem(at: flag) }
    }

    func start(_ support: URL) async throws -> ServerState {
        await ManagedGuestServer(support: support, executable: program, buildID: build,
            log: Log(component: "test", write: { _ in }), betaImport: BetaImportPrompts(
                home: folder.url, choose: prompts.choose, resume: prompts.resume, report: prompts.report,
                dockerFolders: [folder.path("no-docker")])).start()
    }

    /// What the support folder's one parked import kept.
    func parked(_ support: URL) throws -> [String] {
        let fm = FileManager.default
        let records = try fm.contentsOfDirectory(atPath: support.path).filter { $0.hasPrefix("abandoned-") }
        guard records.count == 1 else { return records }
        return try fm.contentsOfDirectory(atPath: support.appendingPathComponent(records[0]).path).sorted()
    }

    /// The runtime's starts, as "<workspace> <mode>".
    func calls() -> [String] {
        ((try? String(contentsOf: folder.path("calls"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// The release record folder each start gave the runtime.
    func permits() -> [String] {
        ((try? String(contentsOf: folder.path("permits"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// The beta's settings are where the beta app reads them, unchanged.
    func betaIsAsItWas(_ support: URL) -> Bool {
        (try? Data(contentsOf: support.appendingPathComponent("server/.env"))) == Self.settings
    }
}
#endif
