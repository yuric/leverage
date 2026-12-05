#if LEVERAGE_PUBLIC_RELEASE && os(macOS)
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

    @Test("A support folder reached through a link keeps the physical path used by Docker and the source checkpoint")
    func physicalSourcePath() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let support = root.appendingPathComponent("leverage"), link = root.appendingPathComponent("link")
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: support)
        defer { try? fm.removeItem(at: root) }
        let captured = try InstalledBetaImport.select(support: link)
        let path = try #require(realpath(support.path, nil))
        defer { free(path) }
        #expect(captured.source.path == String(cString: path))
        #expect(try InstalledBetaImport.existing(support: link)?.source == captured.source)
        #expect(throws: POSIXError.self) { try InstalledBetaImport.select(support: support) }
    }

    @Test("The beta is offered unless the native workspace is marked as having data, until the owner declines or an import starts")
    func offer() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let support = root.appendingPathComponent("leverage"), native = support.appendingPathComponent("native")
        try fm.createDirectory(at: support.appendingPathComponent("server"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        func offered() -> Bool { InstalledBetaImport.offerable(support: support, workspace: native) }
        try Data().write(to: support.appendingPathComponent("server/compose.yaml"))
        #expect(!offered())
        try Data("POSTGRES_PASSWORD=fixture\n".utf8).write(to: support.appendingPathComponent("server/.env"))
        #expect(offered())
        // A native workspace that exists but was never used.
        try fm.createDirectory(at: native.appendingPathComponent("postgres"), withIntermediateDirectories: true)
        #expect(offered())
        // A database an earlier build left without the marker may have data, but
        // only the runtime can read it: the offer stands, the runtime refuses to
        // import over data and marks it, and parking leaves it
        // (ManagedGuestServerTests.unmarkedWorkspaceWithData).
        try Data("17\n".utf8).write(to: native.appendingPathComponent("postgres/PG_VERSION"))
        try Data("{}".utf8).write(to: native.appendingPathComponent("database-secrets.json"))
        #expect(offered())
        try Data().write(to: native.appendingPathComponent(InstalledBetaImport.populatedMarker))
        #expect(!offered())
        try fm.removeItem(at: native.appendingPathComponent(InstalledBetaImport.populatedMarker))
        try InstalledBetaImport.decline(support: support)
        #expect(!offered())
        try fm.removeItem(at: support.appendingPathComponent(InstalledBetaImport.declinedMarker))
        _ = try InstalledBetaImport.select(support: support)
        #expect(!offered())
    }

    @Test("Before-write rollback cannot reopen the beta while the native runtime holds its workspace")
    func heldTargetDisk() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        let support = root.appendingPathComponent("leverage")
        try fm.createDirectory(at: support.appendingPathComponent("native"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = support.appendingPathComponent("native/runtime.lock")
        let fd = open(file.path, O_CREAT | O_RDWR, 0o600)
        defer { close(fd) }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        let selected = InstalledBetaImport(support: support)
        #expect(throws: ImportFailure.self) { try selected.cancelBeforeWrites(docker: nil, home: root, support: support, workspace: support.appendingPathComponent("native")) }
        #expect(fm.fileExists(atPath: file.path))
    }

    @Test("An already committed import reopens without Docker or the original beta")
    func reopenWithoutDocker() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let selected = InstalledBetaImport(support: root)
        try FileManager.default.createDirectory(at: selected.input, withIntermediateDirectories: true)
        try Data("fixture; PostgreSQL verifies the receipt".utf8).write(to: selected.enabledProof)
        // A docker that would leave a mark if anything ran it.
        let docker = root.appendingPathComponent("docker"), ran = root.appendingPathComponent("ran")
        try Data("#!/bin/sh\ntouch '\(ran.path)'\nexit 1\n".utf8).write(to: docker)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: docker.path)
        try await selected.complete(buildID: "fixture", docker: docker, home: root, runtimeRunning: { true })
        #expect(!FileManager.default.fileExists(atPath: ran.path))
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
        let support = root.appendingPathComponent("leverage", isDirectory: true)
        let server = support.appendingPathComponent("server")
        let fm = FileManager.default
        try fm.createDirectory(at: server, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("services: {}".utf8).write(to: server.appendingPathComponent("compose.yaml"))
        let original = Data("fixture environment".utf8)
        let env = server.appendingPathComponent(".env")
        try original.write(to: env)
        let selected = try InstalledBetaImport.select(support: support)
        let host = InstalledBetaJournal(selection: selected, backend: FixtureBeta())
        let target = ImportDestination(version: 1, schema: ImportDestination.schema(of: ["20261201000000"]),
                                       system_identifier: "32", database: "leverage_production", build: "candidate",
                                       migrations: ["20261201000000"])
        let frozen = try host.prepare(target)
        #expect(frozen.phase == "fenced")
        #expect(InstalledBetaImport.folder(env))
        #expect(try Data(contentsOf: selected.work.appendingPathComponent("original.env")) == original)
        try host.cancel()
        #expect(try Data(contentsOf: env) == original)
        let next = try host.prepare(target)
        // A receipt for the cancelled export is refused; the current one hands off.
        var receipt = target
        receipt.generation = frozen.generation
        receipt.sha256 = frozen.sha256
        receipt.stage_id = String(repeating: "a", count: 64)
        #expect(throws: ImportFailure.self) { try host.handoff(receipt) }
        #expect(try JSONDecoder().decode(ImportCheckpoint.self, from: Data(contentsOf: host.file)).phase == "fenced")
        receipt.generation = next.generation
        receipt.sha256 = next.sha256
        let handed = try host.handoff(receipt)
        #expect(handed.phase == "handed-off")
        try selected.publish(JSONEncoder().encode(handed), archive: nil)
        #expect(InstalledBetaImport.regular(selected.enabledProof))
        #expect(InstalledBetaImport.regular(server.appendingPathComponent(InstalledBetaImport.movedNotice)))
        #expect(throws: ImportFailure.self) { try host.cancel() }
        #expect(InstalledBetaImport.folder(env))
    }

    @Test("A staged destination receives only the frozen archive and a checked source commit")
    func privateShares() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("leverage")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let selection = try InstalledBetaImport.select(support: support)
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
    }
}
private final class FixtureBeta: BetaImportBackend {
    let project = "fixture"
    let identity = ImportIdentity(engine: "engine", volume: "fixture_db-data", created: "1")
    func preflight(migrations: [String]) throws {}
    func freeze(to archive: URL) throws -> [ImportWatermark] {
        try Data("fixture archive".utf8).write(to: archive)
        return [ImportWatermark(id: UUID().uuidString, count: 1, last: 1)]
    }
    func retire(expected: [ImportWatermark]) throws {}
    func checkRetired() throws {}
}
#endif
