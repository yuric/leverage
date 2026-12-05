#if LEVERAGE_NATIVE_CANDIDATE && os(macOS)
import Foundation
import Testing
@testable import LeverageAppServices

@Suite("Installed beta import")
struct InstalledBetaImportTests {
    @Test("The Docker process returns its output and pins the selected engine and volume")
    func readVolumeIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("server"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("docker")
        try Data("""
            #!/bin/sh
            case "$*" in
              'context show') echo 'desktop-linux';;
              'context inspect '*) echo 'unix:///fixture.sock';;
              '--host unix:///fixture.sock info '*) echo 'original-engine';;
              '--host unix:///fixture.sock volume inspect '*)
                printf 'fixture_db-data\\tcreated-once\\t{"com.docker.compose.project":"fixture","com.docker.compose.volume":"db-data"}\\n';;
              *) exit 1;;
            esac
            """.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let reader = try InstalledBetaDocker(source: root, project: "fixture", docker: cli, home: root)
        #expect(reader.identity == ImportIdentity(engine: "original-engine", volume: "fixture_db-data", created: "created-once"))
    }

    @Test("A Finder-selected folder keeps the physical path used by Docker and the source checkpoint")
    func physicalSourcePath() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source"), support = root.appendingPathComponent("candidate")
        try fm.createDirectory(at: source.appendingPathComponent("server"), withIntermediateDirectories: true)
        try Data().write(to: source.appendingPathComponent("server/compose.yaml"))
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let captured = try InstalledBetaImport.select(source: source, support: support, workspace: support.appendingPathComponent("native"))
        let path = try #require(realpath(source.path, nil))
        defer { free(path) }
        #expect(captured.source.path == String(cString: path))
    }

    @Test("Starting an import must not truncate a file reached through an app.lock symlink")
    func symlinkedLock() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root.appendingPathComponent("server"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let sentinel = root.appendingPathComponent("sentinel")
        let bytes = Data("preserve".utf8)
        try bytes.write(to: sentinel)
        try fm.createSymbolicLink(at: root.appendingPathComponent("app.lock"), withDestinationURL: sentinel)
        let selected = InstalledBetaImport(source: root, directory: root.appendingPathComponent("import"))
        #expect(throws: AppLockError.self) { try selected.lockSource() }
        #expect(try Data(contentsOf: sentinel) == bytes)
    }

    @Test("Before-write rollback cannot reopen the beta while the native runtime holds its workspace")
    func heldTargetDisk() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        let source = root.appendingPathComponent("source"), support = root.appendingPathComponent("candidate")
        try fm.createDirectory(at: source.appendingPathComponent("server"), withIntermediateDirectories: true)
        try fm.createDirectory(at: support.appendingPathComponent("native"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = support.appendingPathComponent("native/runtime.lock")
        let fd = open(file.path, O_CREAT | O_RDWR, 0o600)
        defer { close(fd) }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        let selected = InstalledBetaImport(source: source, directory: support.appendingPathComponent("runtime-import"))
        #expect(throws: ImportFailure.self) { try selected.cancelBeforeWrites(docker: nil, home: root, support: support, workspace: support.appendingPathComponent("native")) }
        #expect(fm.fileExists(atPath: file.path))
    }

    @Test("An already committed import reopens without Docker or the original beta")
    func reopenWithoutDocker() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let selected = InstalledBetaImport(source: root.appendingPathComponent("unavailable-beta"), directory: root)
        try FileManager.default.createDirectory(at: selected.input, withIntermediateDirectories: true)
        try Data("fixture; PostgreSQL verifies the receipt".utf8).write(to: selected.enabledProof)
        // A docker that would leave a mark if anything ran it.
        let docker = root.appendingPathComponent("docker"), ran = root.appendingPathComponent("ran")
        try Data("#!/bin/sh\ntouch '\(ran.path)'\nexit 1\n".utf8).write(to: docker)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: docker.path)
        try await selected.complete(buildID: "fixture", docker: docker, home: root, runtimeRunning: { true })
        #expect(!FileManager.default.fileExists(atPath: ran.path))
        #expect(!FileManager.default.fileExists(atPath: selected.source.appendingPathComponent("app.lock").path))
    }

    @Test("A missing Docker installation reports how to recover before touching the source")
    func dockerUnavailable() {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(throws: ImportFailure.self) {
            try InstalledBetaDocker(source: source, project: "fixture", docker: nil,
                                    home: FileManager.default.homeDirectoryForCurrentUser)
        }
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }

    @Test("Source capture keeps the original environment and verifies the runtime receipt")
    func sourceHandoff() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let server = source.appendingPathComponent("server")
        let support = root.appendingPathComponent("candidate")
        let fm = FileManager.default
        try fm.createDirectory(at: server, withIntermediateDirectories: true)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("services: {}".utf8).write(to: server.appendingPathComponent("compose.yaml"))
        let original = Data("fixture environment".utf8)
        let env = server.appendingPathComponent(".env")
        try original.write(to: env)
        let selected = try InstalledBetaImport.select(source: source, support: support, workspace: support.appendingPathComponent("native"))
        let backend = FixtureBeta()
        let host = InstalledBetaJournal(selection: selected, backend: backend)
        let target = ImportDestination(version: 1, schema: String(repeating: "b", count: 64),
                                       system_identifier: "32", database: "leverage_production", build: "candidate")
        let locked = try selected.lockSource()
        defer { locked.release() }
        let frozen = try host.prepare(target)
        #expect(frozen.phase == "fenced")
        #expect(backend.staged.last == frozen.generation)
        #expect(InstalledBetaImport.folder(env))
        #expect(try Data(contentsOf: selected.work.appendingPathComponent("original.env")) == original)
        try host.cancel()
        #expect(try Data(contentsOf: env) == original)
        let next = try host.prepare(target)
        var wrong = target
        wrong.generation = frozen.generation
        wrong.sha256 = frozen.sha256
        wrong.stage_id = String(repeating: "a", count: 64)
        #expect(throws: ImportFailure.self) { try host.handoff(wrong) }
        wrong.generation = next.generation
        let hostRoot = selected.directory.appendingPathComponent("host-" + (try #require(next.generation)))
        let inventory = hostRoot.appendingPathComponent("directories.json")
        let originalInventory = try Data(contentsOf: inventory)
        try fm.removeItem(at: inventory)
        // The saved state and the verified inventory are sufficient to enforce
        // this check, even when an earlier native staging marker was lost.
        let legacyMarker = selected.directory.appendingPathComponent("host-files-required")
        if fm.fileExists(atPath: legacyMarker.path) { try fm.removeItem(at: legacyMarker) }
        #expect(throws: ImportFailure.self) { try host.handoff(wrong) }
        let heldState = try JSONDecoder().decode(ImportCheckpoint.self, from: Data(contentsOf: host.file))
        #expect(heldState.phase == "fenced")
        try originalInventory.write(to: inventory)
        let handed = try host.handoff(wrong)
        #expect(handed.phase == "handed-off")
        try selected.publish(JSONEncoder().encode(handed), archive: nil)
        #expect(InstalledBetaImport.regular(selected.enabledProof))
        #expect(throws: ImportFailure.self) { try host.cancel() }
        #expect(InstalledBetaImport.folder(env))
    }

    @Test("A staged destination receives only the frozen archive and a checked source commit")
    func privateShares() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("candidate")
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("server"), withIntermediateDirectories: true)
        try Data("services: {}".utf8).write(to: source.appendingPathComponent("server/compose.yaml"))
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let selection = try InstalledBetaImport.select(source: source, support: support, workspace: support.appendingPathComponent("native"))
        let existing = try InstalledBetaImport.existing(support: support)
        let again = try #require(existing)
        #expect(again.source == selection.source)
        #expect(try FileManager.default.contentsOfDirectory(atPath: selection.input.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: selection.reply.path).isEmpty)
        // The runtime receives a private copy of the archive and the fenced checkpoint only.
        let archive = root.appendingPathComponent("source.dump")
        try Data("archive".utf8).write(to: archive)
        try selection.publish(Data("{}".utf8), archive: archive)
        #expect(try FileManager.default.contentsOfDirectory(atPath: selection.input.path).sorted() == ["fenced.json", "source.dump"])
        let copy = selection.input.appendingPathComponent("source.dump")
        #expect(try Data(contentsOf: copy) == Data("archive".utf8))
        #expect((try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? NSNumber)?.intValue == 0o400)
        #expect(try Data(contentsOf: archive) == Data("archive".utf8))
        let lock = try AppLock(supportFolder: source)
        defer { lock.release() }
        #expect(throws: AppLockError.self) { try selection.lockSource() }
    }
}
private final class FixtureBeta: BetaImportBackend {
    var staged = [String]()
    func stageHostFiles(_ selection: InstalledBetaImport, generation: String, expected: [ImportWatermark]) throws {
        try InstalledBetaHostFiles(selection, generation: generation).stage(logins: [])
        staged.append(generation)
    }
    let project = "fixture"
    let identity = ImportIdentity(engine: "engine", volume: "fixture_db-data", created: "1")
    func preflight(schema: String) throws {}
    func freeze(to archive: URL) throws -> [ImportWatermark] {
        try Data("fixture archive".utf8).write(to: archive)
        return [ImportWatermark(id: UUID().uuidString, count: 1, last: 1)]
    }
    func retire(expected: [ImportWatermark]) throws {}
    func checkRetired() throws {}
}
#endif
