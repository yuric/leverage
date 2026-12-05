#if LEVERAGE_NATIVE_CANDIDATE && os(macOS)
import Foundation
import Testing
@testable import LeverageAppServices

/// The real InstalledBetaDocker and journal against a scripted `docker`
/// (DockerStub): a whole import, and each way an export can stop. The
/// beta's `.env` must stay where the beta app reads it until the fence.
@Suite("Installed beta import through Docker")
struct InstalledBetaDockerTests {
    struct Beta {
        let root, beta, support: URL
        let stub: DockerStub
        let selection: InstalledBetaImport
        static let settings = Data("POSTGRES_PASSWORD=fixture\n".utf8)
        var workspace: URL { support.appendingPathComponent("native") }
        var env: URL { beta.appendingPathComponent("server/.env") }
        var state: URL { selection.work.appendingPathComponent("state.json") }
        var target: ImportDestination {
            ImportDestination(version: 1, schema: stub.schema, system_identifier: "7", database: "leverage_production", build: "build-1")
        }

        init() throws {
            let fm = FileManager.default
            root = try InstalledBetaImport.physical(fm.temporaryDirectory).appendingPathComponent(UUID().uuidString)
            beta = root.appendingPathComponent("leverage")
            support = root.appendingPathComponent("candidate")
            try fm.createDirectory(at: beta.appendingPathComponent("server"), withIntermediateDirectories: true)
            try fm.createDirectory(at: support, withIntermediateDirectories: true)
            try Data("services: {}".utf8).write(to: beta.appendingPathComponent("server/compose.yaml"))
            try Self.settings.write(to: beta.appendingPathComponent("server/.env"))
            stub = try DockerStub(folder: root.appendingPathComponent("bin"), server: beta.appendingPathComponent("server"))
            selection = try InstalledBetaImport.select(source: beta, support: support, workspace: support.appendingPathComponent("native"))
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func journal() throws -> InstalledBetaJournal {
            try InstalledBetaJournal(selection: selection, backend: InstalledBetaDocker(
                source: selection.source, project: nil, docker: stub.program, home: root))
        }

        /// Prepare as the app does, holding the beta's own lock.
        func prepare() throws -> ImportCheckpoint {
            let lock = try selection.lockSource()
            defer { lock.release() }
            return try journal().prepare(target)
        }

        var envIsInPlace: Bool { (try? Data(contentsOf: env)) == Self.settings }
        var phase: String? {
            (try? JSONDecoder().decode(ImportCheckpoint.self, from: Data(contentsOf: state)))?.phase
        }

        /// The native runtime's side: its profile, then a receipt for the
        /// published export, or a named failure.
        func runtime(failing step: String? = nil) -> Task<Void, Error> {
            let reply = selection.reply, input = selection.input, target = target
            return Task.detached {
                try JSONEncoder().encode(target).write(to: reply.appendingPathComponent("target.json"))
                let fenced = input.appendingPathComponent("fenced.json")
                while !FileManager.default.fileExists(atPath: fenced.path) { try await Task.sleep(for: .milliseconds(50)) }
                if let step {
                    try Data(step.utf8).write(to: reply.appendingPathComponent("failed"))
                    return
                }
                let state = try JSONDecoder().decode(ImportCheckpoint.self, from: Data(contentsOf: fenced))
                #expect(try InstalledBetaImport.digest(input.appendingPathComponent("source.dump")) == state.sha256)
                var receipt = target
                receipt.generation = state.generation
                receipt.sha256 = state.sha256
                receipt.stage_id = String(repeating: "c", count: 64)
                try JSONEncoder().encode(receipt).write(to: reply.appendingPathComponent("receipt.json"))
            }
        }
    }

    @Test("A whole import fences the beta, hands off to the runtime's receipt and moves login settings and pending snapshots")
    func wholeImport() async throws {
        let beta = try Beta()
        defer { beta.remove() }
        let fm = FileManager.default
        let login = UUID(), workspace = UUID(), task = UUID(), hash = String(repeating: "d", count: 64)
        let settings = beta.beta.appendingPathComponent("accounts/" + login.uuidString.lowercased())
        try fm.createDirectory(at: settings, withIntermediateDirectories: true)
        try Data("token-free settings".utf8).write(to: settings.appendingPathComponent("settings.json"))
        let snapshot = beta.beta.appendingPathComponent("snapshots/\(task.uuidString.lowercased())/\(hash)")
        try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("<h1>reviewed</h1>".utf8).write(to: snapshot.appendingPathComponent("index.html"))
        try fm.createSymbolicLink(atPath: snapshot.appendingPathComponent("outside").path, withDestinationPath: "/etc/hosts")
        try beta.stub.set("logins", [["id": login.uuidString.lowercased(), "workspace_id": workspace.uuidString.lowercased()]])
        try beta.stub.set("snapshots", [["task_id": task.uuidString.lowercased(), "snapshot_hash": hash]])

        let runtime = beta.runtime()
        try await beta.selection.complete(buildID: "build-1", docker: beta.stub.program, home: beta.root, runtimeRunning: { true })
        try await runtime.value

        #expect(InstalledBetaImport.regular(beta.selection.enabledProof))
        #expect(beta.phase == "handed-off")
        #expect(InstalledBetaImport.folder(beta.env))
        #expect(try fm.contentsOfDirectory(atPath: beta.env.path).isEmpty)
        #expect(try Data(contentsOf: beta.selection.work.appendingPathComponent("original.env")) == Beta.settings)
        #expect(InstalledBetaImport.regular(beta.beta.appendingPathComponent("server/" + InstalledBetaImport.movedNotice)))
        #expect(beta.stub.containers.isEmpty)
        let calls = beta.stub.calls
        #expect(try #require(calls.firstIndex(of: "stop")) < (try #require(calls.firstIndex(of: "verify_log"))))
        #expect(try #require(calls.firstIndex(of: "verify_log")) < (try #require(calls.firstIndex(of: "pg_dump"))))
        let installed = beta.support.appendingPathComponent("accounts/" + login.uuidString.lowercased() + "/settings.json")
        #expect(try Data(contentsOf: installed) == Data("token-free settings".utf8))
        let moved = beta.support.appendingPathComponent("snapshots/\(task.uuidString.lowercased())/\(hash)")
        #expect(try Data(contentsOf: moved.appendingPathComponent("index.html")) == Data("<h1>reviewed</h1>".utf8))
        #expect(try fm.destinationOfSymbolicLink(atPath: moved.appendingPathComponent("outside").path) == "/etc/hosts")
        // A later start needs neither Docker nor the beta's engine.
        try await beta.selection.complete(buildID: "build-1", docker: nil, home: beta.root, runtimeRunning: { true })
        #expect(throws: ImportFailure.self) {
            try beta.selection.cancelBeforeWrites(docker: nil, home: beta.root, support: beta.support, workspace: beta.workspace)
        }
    }

    @Test("Docker Desktop stopped with its CLI present says to open it and changes nothing")
    func engineStopped() throws {
        let beta = try Beta()
        defer { beta.remove() }
        try beta.stub.set("fail", ["info"])
        #expect { try beta.prepare() } throws: { ($0 as? ImportFailure)?.errorDescription == InstalledBetaDocker.engineDown }
        #expect(beta.envIsInPlace)
        #expect(!FileManager.default.fileExists(atPath: beta.selection.work.path))
    }

    @Test("A failed replay and audit is named, the beta keeps its settings and Reopen Beta needs no Docker")
    func replayFails() throws {
        let beta = try Beta()
        defer { beta.remove() }
        try beta.stub.set("fail", ["verify_log"])
        #expect { try beta.prepare() } throws: { ($0 as? ImportFailure)?.errorDescription?.contains("replay and audit") == true }
        #expect(beta.envIsInPlace)
        #expect(beta.phase == "preparing")
        // Docker is gone now; the beta can still be reopened as it was.
        try beta.selection.cancelBeforeWrites(docker: nil, home: beta.root, support: beta.support, workspace: beta.workspace)
        #expect(beta.phase == "cancelled")
        #expect(beta.envIsInPlace)
        #expect(try InstalledBetaImport.existing(support: beta.support) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: beta.support.path).contains { $0.hasPrefix("abandoned-") })
    }

    @Test("A full disk during the export keeps no partial archive and leaves the beta as it was")
    func exportFails() throws {
        let beta = try Beta()
        defer { beta.remove() }
        try beta.stub.set("fail", ["pg_dump"])
        #expect { try beta.prepare() } throws: { ($0 as? ImportFailure)?.errorDescription?.contains("free disk space") == true }
        #expect(beta.envIsInPlace)
        #expect(try FileManager.default.contentsOfDirectory(atPath: beta.selection.work.path) == ["state.json"])
    }

    @Test("A write during the export is refused before the fence")
    func sourceChanges() throws {
        let beta = try Beta()
        defer { beta.remove() }
        try beta.stub.set("write_after_dump", true)
        #expect { try beta.prepare() } throws: { ($0 as? ImportFailure)?.errorDescription?.contains("changed while exporting") == true }
        #expect(beta.envIsInPlace)
    }

    @Test("An approved or deploying live app is refused before the beta's services stop")
    func deployHeldInDocker() throws {
        let beta = try Beta()
        defer { beta.remove() }
        try beta.stub.set("held_deploys", "1")
        #expect { try beta.prepare() } throws: { ($0 as? ImportFailure)?.errorDescription?.contains("waiting for approval") == true }
        #expect(!beta.stub.calls.contains("stop"))
        #expect(beta.envIsInPlace)
    }

    @Test("A crash after the beta's settings are parked resumes; only restoring them needs Docker")
    func crashBetweenPhases() throws {
        let beta = try Beta()
        defer { beta.remove() }
        try beta.stub.set("fail", ["rm-db"])
        #expect(throws: ImportFailure.self) { try beta.prepare() }
        #expect(beta.phase == "exported")
        #expect(InstalledBetaImport.folder(beta.env))
        #expect(throws: ImportFailure.self) {
            try beta.selection.cancelBeforeWrites(docker: nil, home: beta.root, support: beta.support, workspace: beta.workspace)
        }
        #expect(InstalledBetaImport.folder(beta.env))
        try beta.stub.set("fail", [String]())
        #expect(try beta.prepare().phase == "fenced")
        #expect(beta.stub.containers.isEmpty)
        let lock = try beta.selection.lockSource()
        try beta.journal().cancel()
        lock.release()
        #expect(beta.envIsInPlace)
        #expect(beta.phase == "cancelled")
    }

    @Test("Quitting during the export ends the Docker command and leaves the beta as it was")
    func quitDuringExport() async throws {
        let beta = try Beta()
        defer { beta.remove() }
        try beta.stub.set("hang", ["pg_dump"])
        let selection = beta.selection, program = beta.stub.program, root = beta.root, target = beta.target
        let started = Date()
        let export = Task.detached {
            let journal = InstalledBetaJournal(selection: selection, backend: try InstalledBetaDocker(
                source: selection.source, project: nil, docker: program, home: root))
            return try journal.prepare(target)
        }
        while !beta.stub.calls.contains("pg_dump") { try await Task.sleep(for: .milliseconds(50)) }
        export.cancel()
        await #expect(throws: CancellationError.self) { try await export.value }
        #expect(Date().timeIntervalSince(started) < 30)
        #expect(beta.envIsInPlace)
        try beta.selection.cancelBeforeWrites(docker: nil, home: beta.root, support: beta.support, workspace: beta.workspace)
        #expect(beta.phase == "cancelled")
    }

    @Test("A restore the runtime could not verify is reported with the way back to the beta")
    func runtimeFails() async throws {
        let beta = try Beta()
        defer { beta.remove() }
        let runtime = beta.runtime(failing: "stage")
        await #expect { try await beta.selection.complete(buildID: "build-1", docker: beta.stub.program, home: beta.root, runtimeRunning: { true }) }
            throws: { ($0 as? ImportFailure)?.errorDescription?.contains("Reopen Beta") == true }
        try await runtime.value
        // The next start forgets the failure but keeps the profile the export is bound to.
        try beta.selection.prepareForRuntimeStart()
        #expect(!FileManager.default.fileExists(atPath: beta.selection.reply.appendingPathComponent("failed").path))
        #expect(InstalledBetaImport.regular(beta.selection.reply.appendingPathComponent("target.json")))
    }

    @Test("A profile no export is bound to is forgotten before the runtime starts again")
    func staleProfile() throws {
        let beta = try Beta()
        defer { beta.remove() }
        let profile = beta.selection.reply.appendingPathComponent("target.json")
        try Data("{}".utf8).write(to: profile)
        try beta.selection.prepareForRuntimeStart()
        #expect(!FileManager.default.fileExists(atPath: profile.path))
    }

    @Test("A Compose folder recorded through a link and a crash's partial checkpoint still import")
    func linkedFolderAndPartialCheckpoint() throws {
        let beta = try Beta()
        defer { beta.remove() }
        let link = beta.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: beta.beta)
        try beta.stub.set("label_dir", link.appendingPathComponent("server").path)
        try FileManager.default.createDirectory(at: beta.selection.work, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: beta.selection.work.appendingPathComponent(UUID().uuidString))
        #expect(try beta.prepare().phase == "fenced")
    }
}
#endif
