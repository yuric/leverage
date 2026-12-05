#if LEVERAGE_PUBLIC_RELEASE && os(macOS)
import Foundation
import Testing
@testable import LeverageAppServices

/// The real InstalledBetaDocker and journal against a scripted `docker`
/// (DockerStub): a whole import, and each way an export can stop. The
/// beta's `.env` must stay where the beta app reads it until the fence.
@Suite("Installed beta import through Docker")
struct InstalledBetaDockerTests {
    struct Beta {
        /// The beta and the native workspace share this support folder.
        let root, support: URL
        let stub: DockerStub
        let selection: InstalledBetaImport
        static let settings = Data("POSTGRES_PASSWORD=fixture\n".utf8)
        var workspace: URL { support.appendingPathComponent("native") }
        var env: URL { support.appendingPathComponent("server/.env") }
        var state: URL { selection.work.appendingPathComponent("state.json") }
        var target: ImportDestination {
            ImportDestination(version: 1, schema: stub.schema, system_identifier: "7", database: "leverage_production", build: "build-1",
                              migrations: DockerStub.candidate)
        }

        init() throws {
            let fm = FileManager.default
            root = try InstalledBetaImport.physical(fm.temporaryDirectory).appendingPathComponent(UUID().uuidString)
            support = root.appendingPathComponent("leverage")
            try fm.createDirectory(at: support.appendingPathComponent("server"), withIntermediateDirectories: true)
            try Data("services: {}".utf8).write(to: support.appendingPathComponent("server/compose.yaml"))
            try Self.settings.write(to: support.appendingPathComponent("server/.env"))
            try BetaServerFolder.writeReleaseRecord(support)
            stub = try DockerStub(folder: root.appendingPathComponent("bin"), server: support.appendingPathComponent("server"))
            selection = try InstalledBetaImport.select(support: support)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func journal() throws -> InstalledBetaJournal {
            try InstalledBetaJournal(selection: selection, backend: InstalledBetaDocker(
                source: selection.source, project: nil, docker: stub.program, home: root))
        }

        func prepare() throws -> ImportCheckpoint { try journal().prepare(target) }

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

    @Test("A whole import fences the beta and hands off to the runtime's receipt; logins' settings and snapshots stay in place")
    func wholeImport() async throws {
        let beta = try Beta()
        defer { beta.remove() }
        let fm = FileManager.default
        let settings = beta.support.appendingPathComponent("accounts/" + UUID().uuidString.lowercased() + "/settings.json")
        let snapshot = beta.support.appendingPathComponent("snapshots/" + UUID().uuidString.lowercased() + "/index.html")
        for file in [settings, snapshot] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(file.lastPathComponent.utf8).write(to: file)
        }

        let runtime = beta.runtime()
        try await beta.selection.complete(buildID: "build-1", docker: beta.stub.program, home: beta.root, runtimeRunning: { true })
        try await runtime.value

        #expect(InstalledBetaImport.regular(beta.selection.enabledProof))
        #expect(beta.phase == "handed-off")
        #expect(InstalledBetaImport.folder(beta.env))
        #expect(try fm.contentsOfDirectory(atPath: beta.env.path).isEmpty)
        #expect(try Data(contentsOf: beta.selection.work.appendingPathComponent("original.env")) == Beta.settings)
        #expect(InstalledBetaImport.regular(beta.support.appendingPathComponent("server/" + InstalledBetaImport.movedNotice)))
        #expect(beta.stub.containers.isEmpty)
        let calls = beta.stub.calls
        #expect(try #require(calls.firstIndex(of: "stop")) < (try #require(calls.firstIndex(of: "verify_log"))))
        #expect(try #require(calls.firstIndex(of: "verify_log")) < (try #require(calls.firstIndex(of: "pg_dump"))))
        for file in [settings, snapshot] { #expect(try Data(contentsOf: file) == Data(file.lastPathComponent.utf8)) }
        #expect(!calls.contains("logins") && !calls.contains("snapshots"))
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

    @Test("Reopen Beta parks native/ only when the runtime cleared it for this import; a workspace with data stays, marked or not")
    func reopenParksOnlyAClearedWorkspace() throws {
        let fm = FileManager.default
        enum Native: CaseIterable { case cleared, clearedThenMarked, unmarkedFromAnEarlierBuild, marked }
        for native in Native.allCases {
            let beta = try Beta()
            defer { beta.remove() }
            // A cluster and its credentials, as every native build leaves them.
            let cluster = beta.workspace.appendingPathComponent("postgres/PG_VERSION")
            let secrets = beta.workspace.appendingPathComponent("database-secrets.json")
            try fm.createDirectory(at: cluster.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("17\n".utf8).write(to: cluster)
            try Data("{}".utf8).write(to: secrets)
            if [.cleared, .clearedThenMarked].contains(native) {
                // runtime.rb publishes its profile only after it found the database unused and cleared it.
                try JSONEncoder().encode(beta.target).write(to: beta.selection.reply.appendingPathComponent("target.json"))
            }
            if [.clearedThenMarked, .marked].contains(native) {
                try Data().write(to: beta.workspace.appendingPathComponent(InstalledBetaImport.populatedMarker))
            }
            try beta.selection.cancelBeforeWrites(docker: nil, home: beta.root, support: beta.support, workspace: beta.workspace)
            #expect(beta.envIsInPlace)
            let parked = try #require(try fm.contentsOfDirectory(atPath: beta.support.path).first { $0.hasPrefix("abandoned-") })
            let kept = try fm.contentsOfDirectory(atPath: beta.support.appendingPathComponent(parked).path).sorted()
            let moved = native == .cleared
            #expect(kept == (moved ? ["native", "runtime-import"] : ["runtime-import"]), "\(native)")
            #expect(InstalledBetaImport.regular(cluster) == !moved, "\(native)")
            #expect(InstalledBetaImport.regular(secrets) == !moved, "\(native)")
        }
    }

    @Test("Without Docker the runtime still answers first: a refusal over this Mac's data is reported, not Docker")
    func runtimeAnswersBeforeDocker() async throws {
        let beta = try Beta()
        defer { beta.remove() }
        // runtime.rb found data: it marked the workspace and named the step instead of publishing a profile.
        try Data("populated\n".utf8).write(to: beta.selection.reply.appendingPathComponent("failed"))
        await #expect { try await beta.selection.complete(buildID: "build-1", docker: nil, home: beta.root, runtimeRunning: { true }) }
            throws: { ($0 as? ImportFailure)?.errorDescription == InstalledBetaImport.runtimeFailure("populated") }
    }

    @Test("A runtime that answers and then stops is read: its named step, or its profile, comes before 'stopped'")
    func answerBeforeStop() async throws {
        let beta = try Beta()
        defer { beta.remove() }
        let failed = beta.selection.reply.appendingPathComponent("failed")
        try Data("stage\n".utf8).write(to: failed)
        await #expect {
            try await beta.selection.complete(buildID: "build-1", docker: beta.stub.program, home: beta.root, runtimeRunning: { false })
        } throws: { ($0 as? ImportFailure)?.errorDescription == InstalledBetaImport.runtimeFailure("stage") }
        // A profile published just before the runtime stopped is taken; here Docker is what is missing.
        try FileManager.default.removeItem(at: failed)
        try JSONEncoder().encode(beta.target).write(to: beta.selection.reply.appendingPathComponent("target.json"))
        await #expect { try await beta.selection.complete(buildID: "build-1", docker: nil, home: beta.root, runtimeRunning: { false }) }
            throws: { ($0 as? ImportFailure)?.errorDescription?.hasPrefix("Docker Desktop is needed") == true }
        #expect(beta.envIsInPlace)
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

    @Test("A deploy requested while the beta's writers stop is refused before the export and the fence")
    func deployDuringFreeze() throws {
        let beta = try Beta()
        defer { beta.remove() }
        try beta.stub.set("deploy_on_stop", true)
        #expect { try beta.prepare() } throws: { ($0 as? ImportFailure)?.errorDescription?.contains("waiting for approval") == true }
        #expect(beta.stub.calls.contains("stop"))
        #expect(!beta.stub.calls.contains("pg_dump"))
        #expect(beta.envIsInPlace)
    }

    @Test("A beta with the earliest of the destination's migrations is moved; the native workspace runs the rest")
    func earlierBetaSchema() throws {
        let beta = try Beta()
        defer { beta.remove() }
        // As v0.1.0-beta.8 lacks the newest migration of the build that moves it.
        try beta.stub.set("migrations", DockerStub.candidate.dropLast().joined(separator: "\n"))
        #expect(try beta.prepare().phase == "fenced")
        #expect(beta.stub.calls.contains("pg_dump"))
    }

    @Test("A beta newer than this Leverage, or with a migration it does not have, is refused before anything stops")
    func unknownBetaSchema() throws {
        for (applied, reason) in [(DockerStub.candidate + ["20261205000000"], InstalledBetaDocker.newerBeta),
                                  (["20261201000000", "20261202000000"], InstalledBetaDocker.unknownSchema),
                                  (Array(DockerStub.candidate.dropFirst()), InstalledBetaDocker.unknownSchema),
                                  ([], InstalledBetaDocker.unknownSchema)] {
            let beta = try Beta()
            defer { beta.remove() }
            try beta.stub.set("migrations", applied.joined(separator: "\n"))
            #expect { try beta.prepare() } throws: { ($0 as? ImportFailure)?.errorDescription == reason }
            #expect(beta.stub.calls.contains("schema"))
            #expect(!beta.stub.calls.contains("stop"))
            #expect(beta.envIsInPlace)
            #expect(!FileManager.default.fileExists(atPath: beta.selection.work.path))
        }
    }

    @Test("A destination profile without its migrations, or whose migrations are not its schema, is refused")
    func profileMigrations() throws {
        let beta = try Beta()
        defer { beta.remove() }
        for migrations in [nil, Array(DockerStub.candidate.dropLast())] {
            var target = beta.target
            target.migrations = migrations
            #expect { try beta.journal().prepare(target) } throws: {
                ($0 as? ImportFailure)?.errorDescription == "The native workspace returned an invalid database profile."
            }
        }
        #expect(!beta.stub.calls.contains("schema"))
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
        // Without Docker, Reopen Beta and Start New Workspace say what restoring the settings needs.
        #expect {
            try beta.selection.cancelBeforeWrites(docker: nil, home: beta.root, support: beta.support, workspace: beta.workspace)
        } throws: { ($0 as? ImportFailure)?.errorDescription?.hasPrefix("The beta's settings are parked.") == true }
        #expect(InstalledBetaImport.folder(beta.env))
        try beta.stub.set("fail", [String]())
        #expect(try beta.prepare().phase == "fenced")
        #expect(beta.stub.containers.isEmpty)
        try beta.journal().cancel()
        #expect(beta.envIsInPlace)
        #expect(beta.phase == "cancelled")
    }

    @Test("Reopen Beta after the fence leaves the beta's server folder byte for byte, its release record included, while this build checks its own")
    func reopenAfterTheFence() async throws {
        let beta = try Beta()
        defer { beta.remove() }
        let before = try BetaServerFolder.contents(beta.support)
        #expect(await BetaServerFolder.checkRelease(beta.support, build: "5e7a1c2d-6b0f-4e3a-9c41-00000000000a") == .allowed)
        #expect(try beta.prepare().phase == "fenced")
        #expect(await BetaServerFolder.checkRelease(beta.support, build: "5e7a1c2d-6b0f-4e3a-9c41-00000000000a") == .allowed)
        try beta.selection.cancelBeforeWrites(docker: beta.stub.program, home: beta.root, support: beta.support, workspace: beta.workspace)
        #expect(beta.phase == "cancelled")
        #expect(try BetaServerFolder.contents(beta.support) == before)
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
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: beta.support)
        try beta.stub.set("label_dir", link.appendingPathComponent("server").path)
        try FileManager.default.createDirectory(at: beta.selection.work, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: beta.selection.work.appendingPathComponent(UUID().uuidString))
        #expect(try beta.prepare().phase == "fenced")
    }
}
#endif
