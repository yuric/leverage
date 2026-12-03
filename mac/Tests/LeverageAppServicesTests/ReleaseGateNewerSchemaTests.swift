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
// half: a public build reads that marker, reports a newer workspace schema,
// and never starts the API or the sweep over the refused database.

/// Runs every call for real on the fake Docker, except the schema check,
/// which fails as the packaged API does and, when `refuse` names a build,
/// leaves that build's marker first.
private final class SchemaCheckRunner: ProcessRunning, @unchecked Sendable {
    let backups: URL
    let refuse: String?
    let checks = Locked(0)

    init(backups: URL, refuse: String?) {
        self.backups = backups
        self.refuse = refuse
    }

    func run(_ request: SubprocessRequest) async throws -> SubprocessResult {
        guard request.arguments.contains("Leverage::Backup.prepare_public_upgrade!") else {
            return try await SystemProcessRunner().run(request)
        }
        checks.update { $0 += 1 }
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

    private func supervisor(_ fake: FakeDocker, runner: SchemaCheckRunner) -> ServerSupervisor {
        var configuration = ServerSupervisor.Configuration(
            supportFolder: fake.supportFolder, dockerFolders: [fake.binFolder], home: fake.home,
            composeSource: fake.composeSource, imageTag: "release-\(build)-arm64")
        configuration.openProgram = fake.openProgram.path
        configuration.pollInterval = .milliseconds(20)
        configuration.healthTimeout = .seconds(2)
        return ServerSupervisor(configuration: configuration, runner: runner, isPortFree: { _ in true },
                                healthCheck: { _ in fake.isSet("compose-up") }, log: Log(component: "test", write: { _ in }))
    }

    /// The compose subcommands run, each named by what follows `-p <project>`.
    private func composeSteps(_ fake: FakeDocker) -> [[String]] {
        fake.dockerCalls().filter { $0.arguments.first == "compose" }.map { call in
            guard let project = call.arguments.firstIndex(of: "-p") else { return call.arguments }
            return Array(call.arguments.dropFirst(project + 2))
        }
    }

    @Test("this build's refusal marker gives newerWorkspaceSchema, and the API and sweep never start")
    func refusedSchema() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        let runner = SchemaCheckRunner(backups: fake.supportFolder.appendingPathComponent("backups"), refuse: build)
        let server = supervisor(fake, runner: runner)

        #expect(await server.start() == .newerWorkspaceSchema)
        #expect(await server.state() == .newerWorkspaceSchema)
        #expect(runner.checks.value == 1)
        let steps = composeSteps(fake)
        #expect(steps.first == ["up", "-d", "--wait", "db"])
        #expect(!steps.contains(["up", "-d"]), "the API and the sweep stay stopped over a refused database")
    }

    @Test("a failed check without this build's marker is an ordinary failure, not a schema refusal",
          arguments: [nil, "00000000-0000-4000-8000-000000000000"])
    func otherFailures(marker: String?) async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        let runner = SchemaCheckRunner(backups: fake.supportFolder.appendingPathComponent("backups"), refuse: marker)
        let server = supervisor(fake, runner: runner)

        guard case .failed(let reason) = await server.start() else {
            Issue.record("expected an ordinary failure")
            return
        }
        #expect(reason.contains("workspace schema"))
        #expect(!composeSteps(fake).contains(["up", "-d"]))
    }
}
