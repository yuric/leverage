import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageAppServices

// The first public release's withdrawal rehearsal: "refuse a newer schema".
// The packaged API's `Leverage::Backup.prepare_public_upgrade!` refuses a
// database whose schema is newer than the build and leaves
// `.incompatible-<build id>` in the backups folder
// (api/test/integration/backup_restore_test.rb). These tests prove the Mac
// half: a public build runs that check alone, in a one-off `backup`
// container with no dependencies (the `backup` service depends on `api` in
// compose.yaml, so without `--no-deps` Compose would start the API first),
// after stopping an existing installation's API and sweep; it then reads
// the marker, reports a newer workspace schema, and never starts the API or
// the sweep over the refused database.

/// Runs every call through the fake Docker, which records it in order. The
/// schema check then fails as the packaged API does and, when `refuse`
/// names a build, leaves that build's marker first.
private final class SchemaCheckRunner: ProcessRunning, @unchecked Sendable {
    let backups: URL
    let refuse: String?

    init(backups: URL, refuse: String?) {
        self.backups = backups
        self.refuse = refuse
    }

    func run(_ request: SubprocessRequest) async throws -> SubprocessResult {
        let result = try await SystemProcessRunner().run(request)
        guard request.arguments.contains("Leverage::Backup.prepare_public_upgrade!") else { return result }
        if let refuse {
            try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: backups.appendingPathComponent(".incompatible-\(refuse)").path, contents: Data())
        }
        return try await SystemProcessRunner().run(SubprocessRequest(executable: "/usr/bin/false", arguments: [], environment: [:]))
    }
}

@Suite("Release gate: a newer workspace schema is refused before the API starts")
struct ReleaseGateNewerSchemaTests {
    private let build = "8c7f1a0e-4b9d-4d55-9f43-2a6f0c1e7b31"
    private let earlierBuild = "3a1e7c55-0d2b-4f6e-8a90-6b4c2d1e0f97"
    private static let check = ["run", "--rm", "--no-deps", "backup", "bin/rails", "runner", "Leverage::Backup.prepare_public_upgrade!"]

    private func supervisor(_ fake: FakeDocker, runner: SchemaCheckRunner, archive: URL? = nil) -> ServerSupervisor {
        var configuration = ServerSupervisor.Configuration(
            supportFolder: fake.supportFolder, dockerFolders: [fake.binFolder], home: fake.home,
            composeSource: fake.composeSource, imageTag: "release-\(build)-arm64", apiImageArchive: archive)
        configuration.openProgram = fake.openProgram.path
        configuration.pollInterval = .milliseconds(20)
        configuration.healthTimeout = .seconds(2)
        return ServerSupervisor(configuration: configuration, runner: runner, isPortFree: { _ in true },
                                healthCheck: { _ in fake.isSet("compose-up") }, log: Log(component: "test", write: { _ in }))
    }

    /// Every compose call in order, each checked to name the server folder's
    /// compose file and the app's project, and given as what follows `-p <project>`.
    private func composeSteps(_ fake: FakeDocker) -> [[String]] {
        let folder = ServerFiles(supportFolder: fake.supportFolder).folder.path
        let prefix = ["compose", "--project-directory", folder, "-f", folder + "/compose.yaml",
                      "-p", ServerSupervisor.Configuration.defaultComposeProject]
        return fake.dockerCalls().filter { $0.arguments.first == "compose" }.map { call in
            #expect(Array(call.arguments.prefix(prefix.count)) == prefix)
            return Array(call.arguments.dropFirst(prefix.count))
        }
    }

    private func fakeDocker() throws -> FakeDocker {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        return fake
    }

    @Test("a first start checks the schema in a one-off backup container only, and a refusal never starts the API or sweep")
    func refusedSchema() async throws {
        let fake = try fakeDocker()
        let runner = SchemaCheckRunner(backups: fake.supportFolder.appendingPathComponent("backups"), refuse: build)
        let server = supervisor(fake, runner: runner)

        #expect(await server.start() == .newerWorkspaceSchema)
        #expect(await server.state() == .newerWorkspaceSchema)
        #expect(composeSteps(fake) == [["up", "-d", "--wait", "db"], Self.check])
    }

    @Test("an installation of an earlier build stops its API and sweep before the check, and stays stopped on a refusal")
    func existingInstallationStopsFirst() async throws {
        let fake = try fakeDocker()
        try ServerFiles(supportFolder: fake.supportFolder)
            .prepare(composeSource: fake.composeSource, imageTag: "release-\(earlierBuild)-arm64", isPortFree: { _ in true })
        let archive = fake.root.appendingPathComponent("bundle/unused.tar.gz")
        let runner = SchemaCheckRunner(backups: fake.supportFolder.appendingPathComponent("backups"), refuse: build)
        let server = supervisor(fake, runner: runner, archive: archive)

        #expect(await server.start() == .newerWorkspaceSchema)
        #expect(composeSteps(fake) == [["stop", "api", "sweep"], ["up", "-d", "--wait", "db"], Self.check])
    }

    @Test("a failed check without this build's marker is an ordinary failure, not a schema refusal",
          arguments: [nil, "00000000-0000-4000-8000-000000000000"])
    func otherFailures(marker: String?) async throws {
        let fake = try fakeDocker()
        let runner = SchemaCheckRunner(backups: fake.supportFolder.appendingPathComponent("backups"), refuse: marker)
        let server = supervisor(fake, runner: runner)

        guard case .failed(let reason) = await server.start() else {
            Issue.record("expected an ordinary failure")
            return
        }
        #expect(reason.contains("workspace schema"))
        #expect(composeSteps(fake) == [["up", "-d", "--wait", "db"], Self.check])
    }
}
