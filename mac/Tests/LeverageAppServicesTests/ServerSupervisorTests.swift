import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageAppServices

@Suite("ServerSupervisor")
struct ServerSupervisorTests {
    @Test("the health check uses the API transport's session settings: nothing cached, no cookies, no stored credentials")
    func healthCheckSessionKeepsNothing() {
        let configuration = ServerSupervisor.healthCheckConfiguration()
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(configuration.timeoutIntervalForRequest == 5)
    }

    /// A supervisor that searches only the fake's `bin` folder, opens Docker
    /// Desktop with the fake `open`, and checks health through `healthy`.
    private func supervisor(
        _ fake: FakeDocker,
        runner: any ProcessRunning = SystemProcessRunner(),
        probe: RecordingProbe = RecordingProbe(),
        dockerStartTimeout: Duration = .seconds(10),
        healthTimeout: Duration = .seconds(10),
        mcpProgram: URL? = nil,
        apiImageArchive: URL? = nil,
        log: Log = Log(component: "test", write: { _ in }),
        healthy: @escaping @Sendable (URL) async -> Bool
    ) -> ServerSupervisor {
        var configuration = ServerSupervisor.Configuration(
            supportFolder: fake.supportFolder,
            dockerFolders: [fake.binFolder],
            home: fake.home,
            composeSource: fake.composeSource,
            imageTag: "0.1.0-made-up", mcpProgram: mcpProgram, apiImageArchive: apiImageArchive)
        configuration.openProgram = fake.openProgram.path
        configuration.dockerStartTimeout = dockerStartTimeout
        configuration.healthTimeout = healthTimeout
        configuration.pollInterval = .milliseconds(20)
        return ServerSupervisor(
            configuration: configuration, runner: runner, isExecutable: probe.probe,
            isPortFree: { _ in true }, healthCheck: healthy, log: log)
    }

    @Test("only compose up gets the bundled MCP command, with spaces preserved")
    func composeMCPCommand() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        let mcpProgram = fake.root.appendingPathComponent("Applications With Spaces/Leverage.app/Contents/MacOS/LeverageMCP")
        let server = supervisor(
            fake, healthTimeout: Patience.scaled(.seconds(30)), mcpProgram: mcpProgram,
            healthy: { _ in fake.isSet("compose-up") })

        #expect(await server.start() == .running(apiBaseURL: URL(string: "http://127.0.0.1:47130")!))
        let calls = fake.dockerCalls()
        // A first start looks for an earlier database before it writes passwords.
        #expect(calls.map { $0.arguments.first } == ["info", "image", "volume", "compose"])
        #expect(calls.map { $0.environment["LEVERAGE_MCP_COMMAND"] } == [nil, nil, nil, mcpProgram.path])
    }

    @Test("no Docker: dockerMissing, nothing run, and no path outside the given folder looked at")
    func noDocker() async throws {
        let fake = try FakeDocker(withDocker: false)
        let runner = RecordingRunner()
        let probe = RecordingProbe()
        let server = supervisor(fake, runner: runner, probe: probe, healthy: { _ in true })

        #expect(await server.start() == .dockerMissing)
        #expect(await server.state() == .dockerMissing)
        #expect(runner.executables.value.isEmpty)
        #expect(!probe.paths.value.isEmpty)
        #expect(probe.paths.value.allSatisfy { $0.hasPrefix(fake.root.path + "/") })
    }

    @Test("Docker stopped then started: opens Docker Desktop, waits for the engine, then runs")
    func dockerStoppedThenStarted() async throws {
        let fake = try FakeDocker()
        fake.set("docker-starts-when-opened")
        fake.set("image-present")
        let runner = RecordingRunner()
        let probe = RecordingProbe()
        let server = supervisor(fake, runner: runner, probe: probe, healthy: { _ in fake.isSet("compose-up") })

        let reached = await server.start()
        #expect(reached == .running(apiBaseURL: URL(string: "http://127.0.0.1:47130")!))
        #expect(fake.openCalls().map(\.arguments) == [["-a", "Docker"]])
        let commands = fake.dockerCalls().map { $0.arguments.first ?? "" }
        #expect(commands.first == "info")
        #expect(commands.suffix(4) == ["info", "image", "volume", "compose"])
        // Every program run and every path looked at is inside the fake.
        #expect(runner.executables.value.allSatisfy { $0.hasPrefix(fake.root.path + "/") })
        #expect(probe.paths.value.allSatisfy { $0.hasPrefix(fake.root.path + "/") })
    }

    @Test("Docker that does not start in time: dockerNotStarting, and compose is not run")
    func dockerNotStarting() async throws {
        let fake = try FakeDocker()
        let server = supervisor(fake, dockerStartTimeout: .milliseconds(300), healthy: { _ in true })

        #expect(await server.start() == .dockerNotStarting)
        #expect(fake.openCalls().count == 1)
        #expect(!fake.dockerCalls().contains { $0.arguments.first == "compose" })
    }

    @Test("a missing image: imageMissing, and compose is not run")
    func missingImage() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        let server = supervisor(fake, healthy: { _ in true })

        #expect(await server.start() == .imageMissing)
        let image = try #require(fake.dockerCalls().first { $0.arguments.first == "image" })
        #expect(image.arguments == ["image", "inspect", "--format", "{{.Id}}", "leverage-api:0.1.0-made-up"])
        #expect(!fake.dockerCalls().contains { $0.arguments.first == "compose" })
        #expect(fake.openCalls().isEmpty)
    }

    @Test("a missing image is loaded from the release bundle and inspected again before compose")
    func installedFromBundle() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        let archive = fake.root.appendingPathComponent("bundle/API Image.tar.gz")
        try Data("made-up image".utf8).write(to: archive)
        let server = supervisor(fake, apiImageArchive: archive, healthy: { _ in fake.isSet("compose-up") })

        #expect(await server.start() == .running(apiBaseURL: URL(string: "http://127.0.0.1:47130")!))
        let calls = fake.dockerCalls().map(\.arguments)
        let inspect = ["image", "inspect", "--format", "{{.Id}}", "leverage-api:0.1.0-made-up"]
        #expect(calls.map(\.first) == ["info", "image", "image", "image", "volume", "compose"])
        #expect(Array(calls.dropFirst().prefix(3)) == [inspect, ["image", "load", "--input", archive.path], inspect])
    }

    @Test("an image already installed in Docker does not read the release archive")
    func alreadyInstalled() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        let archive = fake.root.appendingPathComponent("bundle/unused.tar.gz")
        let server = supervisor(fake, apiImageArchive: archive, healthy: { _ in fake.isSet("compose-up") })

        #expect(await server.start() == .running(apiBaseURL: URL(string: "http://127.0.0.1:47130")!))
        #expect(fake.dockerCalls().map { $0.arguments.first } == ["info", "image", "volume", "compose"])
    }

    @Test("an unloadable archive or wrong tag prevents compose and can be retried",
          arguments: ["image-load-fails", "image-load-wrong-tag"])
    func installationFails(marker: String) async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set(marker)
        let archive = fake.root.appendingPathComponent("bundle/leverage-api.tar.gz")
        try Data("made-up image".utf8).write(to: archive)
        let server = supervisor(fake, apiImageArchive: archive, healthy: { _ in fake.isSet("compose-up") })

        guard case .failed(let reason) = await server.start() else {
            Issue.record("expected failed")
            return
        }
        if marker == "image-load-fails" {
            #expect(reason.contains("unreadable image archive"))
        } else {
            #expect(reason.contains("did not install leverage-api:0.1.0-made-up"))
        }
        #expect(!fake.dockerCalls().contains { $0.arguments.first == "compose" })
        #expect(!FileManager.default.fileExists(
            atPath: fake.supportFolder.appendingPathComponent("server/.env").path))

        fake.set(marker, false)
        #expect(await server.start() == .running(apiBaseURL: URL(string: "http://127.0.0.1:47130")!))
        #expect(fake.dockerCalls().filter { $0.arguments.starts(with: ["image", "load"]) }.count == 2)
    }

    @Test("compose up in the server folder, then waits until healthy")
    func composeUpThenHealthy() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        let asked = Locked<[URL]>([])
        let server = supervisor(fake, healthy: { url in
            let count = asked.update { $0.append(url); return $0.count }
            return fake.isSet("compose-up") && count >= 3
        })

        #expect(await server.start() == .running(apiBaseURL: URL(string: "http://127.0.0.1:47130")!))
        #expect(await server.state() == .running(apiBaseURL: URL(string: "http://127.0.0.1:47130")!))
        #expect(asked.value.count == 3)
        #expect(asked.value.allSatisfy { $0.absoluteString == "http://127.0.0.1:47130" })

        let compose = try #require(fake.dockerCalls().first { $0.arguments.first == "compose" })
        let serverFolder = fake.supportFolder.appendingPathComponent("server").path
        #expect(compose.arguments == [
            "compose", "--project-directory", serverFolder, "-f", serverFolder + "/compose.yaml",
            "-p", "leverage-app", "up", "-d",
        ])
        #expect(compose.workingDirectory == serverFolder)
        #expect(fake.openCalls().isEmpty)
    }

    @Test("every docker command gets exactly HOME and the PATH of PK-2")
    func dockerEnvironment() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        let server = supervisor(fake, healthy: { _ in fake.isSet("compose-up") })

        _ = await server.start()
        let calls = fake.dockerCalls()
        #expect(calls.map { $0.arguments.first } == ["info", "image", "volume", "compose"])
        for call in calls {
            #expect(call.environment == [
                "HOME": fake.home.path,
                "PATH": "\(fake.binFolder.path):/Applications/Docker.app/Contents/Resources/bin:/usr/bin:/bin",
            ])
        }
    }

    @Test("the compose project name comes from LEVERAGE_COMPOSE_PROJECT, default leverage-app")
    func projectName() {
        #expect(ServerSupervisor.Configuration.composeProject(environment: [:]) == "leverage-app")
        #expect(ServerSupervisor.Configuration.composeProject(environment: ["LEVERAGE_COMPOSE_PROJECT": "smoke-1"])
            == "smoke-1")
        #expect(ServerSupervisor.Configuration.composeProject(environment: ["LEVERAGE_COMPOSE_PROJECT": ""])
            == "leverage-app")
    }

    @Test("a support folder of its own gets a compose project of its own, so it never takes over the owner's server")
    func projectNameFollowsSupportFolder() throws {
        let home = URL(fileURLWithPath: "/Users/made-up", isDirectory: true)
        func name(_ environment: [String: String]) -> String {
            ServerSupervisor.Configuration.composeProject(environment: environment, home: home)
        }
        #expect(name([:]) == "leverage-app")
        #expect(name(["LEVERAGE_SUPPORT_DIR": "/Users/made-up/Library/Application Support/leverage"]) == "leverage-app")
        let first = name(["LEVERAGE_SUPPORT_DIR": "/tmp/a"])
        #expect(first != "leverage-app")
        #expect(first.hasPrefix("leverage-app-"))
        #expect(first.wholeMatch(of: /[a-z0-9][a-z0-9_-]*/) != nil)
        #expect(first == name(["LEVERAGE_SUPPORT_DIR": "/tmp/a"]))
        #expect(first == name(["LEVERAGE_SUPPORT_DIR": "/tmp/a/"]))
        #expect(first != name(["LEVERAGE_SUPPORT_DIR": "/tmp/b"]))
        #expect(name(["LEVERAGE_SUPPORT_DIR": "/tmp/a", "LEVERAGE_COMPOSE_PROJECT": "smoke-1"]) == "smoke-1")
        // A relative folder is ignored by SupportFolder, so the default stays.
        #expect(name(["LEVERAGE_SUPPORT_DIR": "relative/folder"]) == "leverage-app")
        let suffix = try #require(SupportFolder(environment: ["LEVERAGE_SUPPORT_DIR": "/tmp/a"], home: home).isolationSuffix)
        #expect(first == "leverage-app-\(suffix)")
        #expect(SupportFolder(environment: [:], home: home).isolationSuffix == nil)
    }

    @Test("compose up failing: failed, with a reason for the log")
    func composeFails() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        fake.set("compose-fails")
        let server = supervisor(fake, healthy: { _ in true })

        guard case .failed(let reason) = await server.start() else {
            Issue.record("expected failed")
            return
        }
        #expect(reason.contains("compose up failed, made up"))
    }

    @Test("a database still in Docker with its passwords gone: nothing is written and compose is not run")
    func passwordsGoneDatabaseKept() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        fake.set("volume-present")
        let server = supervisor(fake, healthy: { _ in fake.isSet("compose-up") })
        #expect(await server.start() == .databasePasswordsMissing)
        #expect(await server.state() == .databasePasswordsMissing)
        let docker = fake.calls().filter { $0.program == "docker" }.map(\.call.arguments)
        #expect(docker.contains(["volume", "inspect", "leverage-app_db-data"]))
        #expect(!docker.contains { $0.first == "compose" })
        #expect(!FileManager.default.fileExists(
            atPath: fake.supportFolder.appendingPathComponent("server/.env").path))
    }

    @Test("a retired workspace's environment directory blocks startup even if volume inspection fails",
          arguments: [true, false])
    func retiredEnvironmentDeniesStart(volumePresent: Bool) async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        if volumePresent { fake.set("volume-present") }
        let environment = fake.supportFolder.appendingPathComponent("server/.env", isDirectory: true)
        try FileManager.default.createDirectory(at: environment, withIntermediateDirectories: true)
        let server = supervisor(fake, healthy: { _ in true })
        let state = await server.start()
        if volumePresent {
            #expect(state == .databasePasswordsMissing)
        } else if case .failed = state {
        } else {
            Issue.record("the retired workspace must stay stopped when volume inspection fails")
        }
        #expect(!fake.dockerCalls().contains { $0.arguments.first == "compose" })
        #expect(try FileManager.default.contentsOfDirectory(atPath: environment.path).isEmpty)
    }

    @Test("a first start, with no database volume yet, writes the passwords and runs compose")
    func firstStartMakesPasswords() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        let server = supervisor(fake, healthy: { _ in fake.isSet("compose-up") })
        guard case .running = await server.start() else {
            Issue.record("expected running")
            return
        }
        #expect(ServerFiles(supportFolder: fake.supportFolder).hasDatabasePassword())
    }

    @Test("with the passwords kept, the volume is not looked at")
    func keptPasswordsSkipVolumeCheck() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        fake.set("volume-present")
        try ServerFiles(supportFolder: fake.supportFolder).prepare(
            composeSource: fake.composeSource, imageTag: "0.1.0-made-up", isPortFree: { _ in true })
        let server = supervisor(fake, healthy: { _ in fake.isSet("compose-up") })
        guard case .running = await server.start() else {
            Issue.record("expected running")
            return
        }
        #expect(!fake.calls().contains { $0.call.arguments.first == "volume" })
    }

    @Test("the reason a start failed is kept in the app's log file under the support folder")
    func failureReachesLogFile() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        fake.set("compose-fails")
        let file = AppLogFile(supportFolder: fake.supportFolder, alsoWrite: { _ in })
        let server = supervisor(fake, log: Log(component: "app", write: file.write), healthy: { _ in true })
        guard case .failed = await server.start() else {
            Issue.record("expected failed")
            return
        }
        let written = try String(contentsOf: file.url, encoding: .utf8)
        #expect(written.contains("docker compose up failed"))
        #expect(file.url == fake.supportFolder.appendingPathComponent("logs/app.log"))
    }

    @Test("a server that never answers its health check: failed")
    func neverHealthy() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        let server = supervisor(fake, healthTimeout: .milliseconds(200), healthy: { _ in false })

        guard case .failed = await server.start() else {
            Issue.record("expected failed")
            return
        }
    }

    @Test("Check again after Docker was missing finds it once installed")
    func checkAgain() async throws {
        let fake = try FakeDocker()
        let elsewhere = try fake.folder.folder("not-yet")
        var configuration = ServerSupervisor.Configuration(
            supportFolder: fake.supportFolder, dockerFolders: [elsewhere], home: fake.home,
            composeSource: fake.composeSource, imageTag: "0.1.0-made-up")
        configuration.openProgram = fake.openProgram.path
        configuration.pollInterval = .milliseconds(20)
        fake.set("engine-running")
        fake.set("image-present")
        let server = ServerSupervisor(
            configuration: configuration, isPortFree: { _ in true },
            healthCheck: { _ in fake.isSet("compose-up") }, log: Log(component: "test", write: { _ in }))

        #expect(await server.start() == .dockerMissing)
        try FileManager.default.copyItem(at: fake.docker, to: elsewhere.appendingPathComponent("docker"))
        #expect(await server.start() == .running(apiBaseURL: URL(string: "http://127.0.0.1:47130")!))
    }

    @Test("after running, a start whose server stopped answering goes through Docker again and opens it once")
    func runningThenDockerQuit() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        fake.set("docker-starts-when-opened")
        let server = supervisor(fake, healthy: { _ in fake.isSet("compose-up") })
        let running = ServerState.running(apiBaseURL: URL(string: "http://127.0.0.1:47130")!)
        #expect(await server.start() == running)
        #expect(fake.openCalls().isEmpty)

        // Docker Desktop quits: the engine and the containers are gone.
        fake.set("engine-running", false)
        fake.set("compose-up", false)

        #expect(await server.start() == running)
        #expect(fake.openCalls().map(\.arguments) == [["-a", "Docker"]])
        #expect(fake.dockerCalls().filter { $0.arguments.first == "compose" }.count == 2)
    }

    @Test("a start while the server still answers runs nothing")
    func runningStillAnswers() async throws {
        let fake = try FakeDocker()
        fake.set("engine-running")
        fake.set("image-present")
        let server = supervisor(fake, healthy: { _ in fake.isSet("compose-up") })
        _ = await server.start()
        let before = fake.calls().count

        #expect(await server.start() == .running(apiBaseURL: URL(string: "http://127.0.0.1:47130")!))
        #expect(fake.calls().count == before)
    }
}
