#if LEVERAGE_MANAGED_IMAGE_REHEARSAL || LEVERAGE_PUBLIC_RELEASE
import Foundation
import LeverageKit
import Testing

@testable import LeverageHelper

private func childBundle(_ tools: URL) -> URL {
    tools.deletingLastPathComponent().appendingPathComponent("Helpers/Leverage Image Builder.app")
}

@Suite("Managed Hosted apps images")
struct ManagedHostedImageTests {
    @Test("A missing packaged image tool holds the build for a Leverage repair", arguments: ["builder", "crane"])
    func missingPackagedTool(_ missing: String) async throws {
        let fixture = try HostedRig()
        let present = missing == "crane"
            ? childBundle(fixture.rig.toolDir).appendingPathComponent("Contents/MacOS/ImageBuilder")
            : fixture.rig.toolDir.appendingPathComponent("crane")
        try write("#!/bin/sh\nexit 87\n", to: present, executable: true)
        let hosted = try configured(fixture, publicRelease: false)

        #expect(await hosted.perform(fixture.request(.snapshotWork)))
        let snapshot = try #require(fixture.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self))
        #expect(!(await hosted.perform(fixture.request(.buildImage, snapshotHash: snapshot.snapshotHash))))
        #expect(fixture.body(.reportBuildUnavailable, as: ReportBuildUnavailableRequest.self)?.cause
                == .bundledImageToolsUnavailable)
        #expect(fixture.rig.calls(.recordImageDigest).isEmpty)
        #expect(fixture.dockerCalls().isEmpty)
    }

    @Test("The private helper starts the nested builder and refuses incomplete output")
    func nestedBuilderFailure() async throws {
        let fixture = try HostedRig()
        let builder = childBundle(fixture.rig.toolDir).appendingPathComponent("Contents/MacOS/ImageBuilder")
        try write(#"""
            #!/bin/sh
            set -eu
            test "$#" = 3
            test -f "$1/leverage-app.json"
            test -f "$2/Dockerfile"
            test -f "$2/Dockerfile.dockerignore"
            test ! -e "$3"
            test -z "${SOME_OTHER_SECRET:-}"
            printf called > "$(dirname "$0")/invoked"
            mkdir -p "$3/export"
            """#, to: builder, executable: true)
        try write("#!/bin/sh\nexit 88\n", to: fixture.rig.toolDir.appendingPathComponent("crane"), executable: true)
        let hosted = try configured(fixture, publicRelease: false)
        #expect(await hosted.perform(fixture.request(.snapshotWork)))
        let hash = try #require(fixture.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash)
        #expect(!(await hosted.perform(fixture.request(.buildImage, snapshotHash: hash))))
        #expect(FileManager.default.fileExists(atPath: builder.deletingLastPathComponent().appendingPathComponent("invoked").path))
        #expect(fixture.rig.calls(.recordImageDigest).isEmpty)
        #expect(fixture.dockerCalls().isEmpty)
    }


    #if os(macOS)
    @Test("The signed child returns a verified task image to the private helper",
          .enabled(if: ProcessInfo.processInfo.environment["LEVERAGE_TEST_IMAGE_BUILDER"] != nil))
    func signedChildBuild() async throws {
        let fixture = try HostedRig()
        let supplied = try #require(ProcessInfo.processInfo.environment["LEVERAGE_TEST_IMAGE_BUILDER"])
        let bundle = childBundle(fixture.rig.toolDir)
        try FileManager.default.createDirectory(at: bundle.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: supplied), to: bundle)
        let binary = bundle.appendingPathComponent("Contents/MacOS/ImageBuilder")
        func appleTool(_ executable: String, _ arguments: [String]) async throws -> String {
            let result = try await Subprocess.run(SubprocessRequest(
                executable: executable, arguments: arguments, environment: ["PATH": "/usr/bin:/bin"],
                timeLimit: .seconds(30)))
            try #require(result.succeeded)
            return String(decoding: result.standardOutput, as: UTF8.self)
        }
        let requirement = #"anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and identifier "local.leverage.image-builder""#
        _ = try await appleTool("/usr/bin/codesign", ["--verify", "--strict", "-R=" + requirement, bundle.path])
        let archs = try await appleTool("/usr/bin/lipo", ["-archs", binary.path])
        #expect(archs.trimmingCharacters(in: .whitespacesAndNewlines) == "arm64")
        let version = try await appleTool("/usr/bin/xcrun", ["vtool", "-show-build", binary.path])
        let fields = version.split(separator: "\n").map { $0.split(whereSeparator: { $0.isWhitespace }) }
        #expect(fields.contains(["platform", "MACOS"]))
        #expect(fields.contains(["minos", "14.0"]))
        try write("#!/bin/sh\nexit 88\n", to: fixture.rig.toolDir.appendingPathComponent("crane"), executable: true)
        try write(#"{"stack":"static_site"}"#, to: fixture.work.appendingPathComponent(AppManifest.fileName))
        let hosted = try configured(fixture, publicRelease: false)
        #expect(await hosted.perform(fixture.request(.snapshotWork)))
        let hash = try #require(fixture.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash)
        #expect(await hosted.perform(fixture.request(.buildImage, snapshotHash: hash)))
        let digest = try #require(fixture.body(.recordImageDigest, as: RecordImageDigestRequest.self)?.imageDigest)
        let retained = hosted.hostedFolder.appendingPathComponent("images/\(fixture.task.contractString)/\(digest)")
        try HostedOCILayout.verify(#require(WorkSnapshot.OpenFolder.openNotLink(retained)), digest: digest)
        #expect(fixture.dockerCalls().isEmpty)
    }
    #endif

    #if LEVERAGE_MANAGED_CANDIDATE || LEVERAGE_PUBLIC_RELEASE
    @Test("The installer and the public build use only the bundled image tools, never Docker")
    func candidateUsesBundledTools() async throws {
        #expect(HostedEndpoints.isPublicRelease)
        let environment = [EnvironmentKeys.hostingURL: "http://127.0.0.1:47157"]
        #expect(HostedEndpoints.hostingURL(environment: environment) == HostedEndpoints.publicHostingOrigin)
        let fixture = try HostedRig()
        let hosted = try configured(fixture)
        // The tools are the ones beside the helper's own executable, in the app bundle.
        let tool = try #require(hosted.imageTool as? ManagedImageTool)
        #expect(tool.tools.standardizedFileURL == fixture.rig.toolDir.standardizedFileURL)
        #expect(await hosted.perform(fixture.request(.snapshotWork)))
        let hash = try #require(fixture.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash)
        #expect(!(await hosted.perform(fixture.request(.buildImage, snapshotHash: hash))))
        #expect(fixture.body(.reportBuildUnavailable, as: ReportBuildUnavailableRequest.self)?.cause
                == .bundledImageToolsUnavailable)
        #expect(fixture.dockerCalls().isEmpty)
    }
    #else
    @Test("A source build's helper told it is public keeps Docker even when compiled with rehearsal tools enabled")
    func publicHelperUsesDocker() async throws {
        let fixture = try HostedRig()
        try write("#!/bin/sh\nexit 87\n", to: childBundle(fixture.rig.toolDir).appendingPathComponent("Contents/MacOS/ImageBuilder"), executable: true)
        try write("#!/bin/sh\nexit 87\n", to: fixture.rig.toolDir.appendingPathComponent("crane"), executable: true)
        let hosted = try configured(fixture, publicRelease: true)

        #expect(hosted.imageTool is DockerTool)
        #expect(await hosted.perform(fixture.request(.snapshotWork)))
        let snapshot = try #require(fixture.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self))
        #expect(await hosted.perform(fixture.request(.buildImage, snapshotHash: snapshot.snapshotHash)))
        #expect(fixture.rig.calls(.recordImageDigest).count == 1)
        #expect(fixture.dockerArguments().contains { $0.first == "buildx" })
    }

    #endif

    private func configured(_ fixture: HostedRig, publicRelease: Bool = HostedEndpoints.isPublicRelease) throws -> HostedApps {
        var environment = fixture.rig.settings.environment
        environment[EnvironmentKeys.apiURL] = "http://127.0.0.1:47131"
        environment[EnvironmentKeys.supportDir] = fixture.rig.support.path
        environment[EnvironmentKeys.toolDir] = fixture.rig.toolDir.path
        let helper = fixture.rig.toolDir.appendingPathComponent("LeverageHelper")
        let configuration = try HelperConfiguration(helperToken: MadeUp.helperToken, environment: environment, executablePath: helper.path, publicRelease: publicRelease)
        return HostedApps(
            api: fixture.rig.api, hosting: nil, settings: configuration.settings,
            timings: fastHosted, log: quietLog)
    }
}

@Suite("Managed Hosted apps image storage")
struct ManagedImageStorageTests {
    @Test("The pusher verifies the retained manifest and every blob before sending to the registry")
    func verifiesRetainedImage() async throws {
        let fixture = try HostedRig()
        let tool = ManagedImageTool(tools: fixture.rig.toolDir, supportFolder: fixture.rig.support, timings: fastHosted)
        let hosted = fixture.hosted.hostedFolder
        let taskFolder = hosted.appendingPathComponent("images/\(fixture.task.contractString)")
        let (digest, layer) = try writeLayout(to: taskFolder)
        let marker = fixture.rig.toolDir.appendingPathComponent("crane-called")
        try write(#"""
            #!/bin/sh
            set -eu
            test "$HOME" = "$DOCKER_CONFIG"
            test -f "$DOCKER_CONFIG/config.json"
            test "$(stat -f '%Lp' "$DOCKER_CONFIG/config.json" 2>/dev/null || stat -c '%a' "$DOCKER_CONFIG/config.json")" = 600
            grep -q 'auths' "$DOCKER_CONFIG/config.json"
            ! grep -Eq 'credsStore|credHelpers' "$DOCKER_CONFIG/config.json"
            if [ "$1" = digest ]; then
              printf '%s\n' 'sha256:\#(digest)'
              exit 0
            fi
            test "$1" = push
            test "$2" = "$HOME/verified"
            test "$3" = '123456789012.dkr.ecr.us-east-1.amazonaws.com/apps/test:aaaaaaaaaaaaaaaaaaaaaaaaaa-\#(digest.prefix(12))'
            printf '%s\n' "$@" > "$(/usr/bin/dirname "$0")/crane-called"
            """#, to: fixture.rig.toolDir.appendingPathComponent("crane"), executable: true)
        let grant = PushGrant(
            grantID: "grant_" + String(repeating: "a", count: 26), imageDigest: digest, newApp: true,
            app: HostedApp(appID: "test", name: "test", address: "https://test", state: .reserved,
                           shared: false, databaseFull: false),
            registry: "123456789012.dkr.ecr.us-east-1.amazonaws.com", repository: "123456789012.dkr.ecr.us-east-1.amazonaws.com/apps/test",
            credentials: RegistryCredentials(username: "test", password: StandInHostingService.registryPassword),
            expiresAt: "2026-12-01T10:15:00.000Z")

        let bytes = try Data(contentsOf: layer)
        let alternate = fixture.rig.toolDir.appendingPathComponent("alternate-layer")
        try bytes.write(to: alternate)
        try FileManager.default.removeItem(at: layer)
        try FileManager.default.createSymbolicLink(at: layer, withDestinationURL: alternate)
        await #expect(throws: (any Error).self) {
            try await tool.push(taskID: fixture.task, digest: digest, grant: grant, configParent: hosted)
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        try FileManager.default.removeItem(at: layer)
        try Data(bytes.map { $0 ^ 1 }).write(to: layer)
        await #expect(throws: (any Error).self) {
            try await tool.push(taskID: fixture.task, digest: digest, grant: grant, configParent: hosted)
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        try bytes.write(to: layer)
        #expect(try await tool.push(taskID: fixture.task, digest: digest, grant: grant, configParent: hosted) == digest)
        #expect(!(try String(contentsOf: marker, encoding: .utf8)).contains(StandInHostingService.registryPassword))
        #expect(try FileManager.default.contentsOfDirectory(atPath: hosted.path) == ["images"])
        for script in ["exit 1", "if [ \"$1\" = digest ]; then echo sha256:wrong; fi"] {
            try write("#!/bin/sh\n" + script + "\n", to: fixture.rig.toolDir.appendingPathComponent("crane"), executable: true)
            await #expect(throws: (any Error).self) {
                try await tool.push(taskID: fixture.task, digest: digest, grant: grant, configParent: hosted)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: hosted.path) == ["images"])
        }
        let tag = DockerTool.localTag(taskID: fixture.task, digest: digest)
        #expect(await tool.listImages(taskID: fixture.task) == [tag])
        #expect(!(await tool.removeImages(tags: [tag], taskID: UUID())))
        #expect(await tool.removeImages(tags: [tag], taskID: fixture.task))
        #expect(await tool.listImages(taskID: fixture.task) == [])
    }

    @Test("The pusher refuses a grant for another digest or a repository outside the grant's registry",
          arguments: ["other digest", "other host", "other port", "no path", "uppercase path"])
    func refusesMismatchedGrant(_ issue: String) async throws {
        let fixture = try HostedRig()
        let tools = fixture.rig.toolDir
        let tool = ManagedImageTool(tools: tools, supportFolder: fixture.rig.support, timings: fastHosted)
        let hosted = fixture.hosted.hostedFolder
        let (digest, _) = try writeLayout(to: hosted.appendingPathComponent("images/\(fixture.task.contractString)"))
        let marker = tools.appendingPathComponent("crane-called")
        try write(#"""
            #!/bin/sh
            touch "$(/usr/bin/dirname "$0")/crane-called"
            if [ "$1" = digest ]; then printf '%s\n' 'sha256:\#(digest)'; fi
            """#, to: tools.appendingPathComponent("crane"), executable: true)
        let registry = "123456789012.dkr.ecr.us-east-1.amazonaws.com"
        let (imageDigest, repository): (String, String) = switch issue {
        case "other digest": (String(repeating: "b", count: 64), "\(registry)/apps/test")
        case "other host": (digest, "registry.example.com/apps/test")
        case "other port": (digest, "123456789012.dkr.ecr.us-east-1.amazonaws.com:444/apps/test")
        case "no path": (digest, registry)
        default: (digest, "\(registry)/Apps/Test")
        }
        await #expect(throws: (any Error).self) {
            try await tool.push(taskID: fixture.task, digest: digest,
                                grant: pushGrant(digest: imageDigest, registry: registry, repository: repository),
                                configParent: hosted)
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path), "crane never runs for a refused grant")
        #expect(try FileManager.default.contentsOfDirectory(atPath: hosted.path) == ["images"])

        // The same image and pusher accept the grant that names them.
        let valid = pushGrant(digest: digest, registry: registry, repository: "\(registry)/apps/test")
        #expect(try await tool.push(taskID: fixture.task, digest: digest, grant: valid, configParent: hosted) == digest)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("A public build sends the registry credential only to the hosting service's HTTPS registry",
          arguments: ["127.0.0.1:44123", "localhost:5000", "registry.local", "10.0.0.5", "192.168.1.2:443",
                      "123456789012.dkr.ecr.us-east-1.amazonaws.com:80", "123456789012.dkr.ecr.us-west-2.amazonaws.com"])
    func publicRegistryOnly(_ registry: String) async throws {
        #expect(!ManagedImageTool.acceptsRegistry(registry, publicRelease: true))
        #expect(ManagedImageTool.acceptsRegistry("123456789012.dkr.ecr.us-east-1.amazonaws.com", publicRelease: true))
        let fixture = try HostedRig()
        let tools = fixture.rig.toolDir
        let tool = ManagedImageTool(tools: tools, supportFolder: fixture.rig.support, timings: fastHosted)
        let hosted = fixture.hosted.hostedFolder
        let (digest, _) = try writeLayout(to: hosted.appendingPathComponent("images/\(fixture.task.contractString)"))
        let marker = tools.appendingPathComponent("crane-called")
        try write(#"""
            #!/bin/sh
            touch "$(/usr/bin/dirname "$0")/crane-called"
            if [ "$1" = digest ]; then printf '%s\n' 'sha256:\#(digest)'; fi
            """#, to: tools.appendingPathComponent("crane"), executable: true)
        let grant = pushGrant(digest: digest, registry: registry, repository: "\(registry)/apps/test")
        if HostedEndpoints.isPublicRelease {
            await #expect(throws: (any Error).self) {
                try await tool.push(taskID: fixture.task, digest: digest, grant: grant, configParent: hosted)
            }
            #expect(!FileManager.default.fileExists(atPath: marker.path), "crane never gets the credential")
            #expect(try FileManager.default.contentsOfDirectory(atPath: hosted.path) == ["images"])
        } else {
            // A private rehearsal build may push to a stand-in registry.
            #expect(try await tool.push(taskID: fixture.task, digest: digest, grant: grant, configParent: hosted) == digest)
            #expect(FileManager.default.fileExists(atPath: marker.path))
        }
    }

    private func pushGrant(digest: String, registry: String, repository: String) -> PushGrant {
        PushGrant(
            grantID: "grant_" + String(repeating: "a", count: 26), imageDigest: digest, newApp: true,
            app: HostedApp(appID: "test", name: "test", address: "https://test", state: .reserved,
                           shared: false, databaseFull: false),
            registry: registry, repository: repository,
            credentials: RegistryCredentials(username: "test", password: StandInHostingService.registryPassword),
            expiresAt: "2026-12-01T10:15:00.000Z")
    }

    @Test("The child receives the snapshot and definitions and the helper retains the verified export across repeated builds")
    func buildsSnapshot() async throws {
        let fixture = try HostedRig()
        let tools = fixture.rig.toolDir
        let support = fixture.rig.support.appendingPathComponent("quote \" and comma,")
        let hosted = support.appendingPathComponent("hosted")
        let (digest, layer) = try writeLayout(to: tools)
        let snapshot = tools.appendingPathComponent("snapshot")
        try write("submitted work", to: snapshot.appendingPathComponent("page"))
        try installBuilder(in: hosted, tools: tools, snapshot: snapshot, dockerfile: "FROM scratch",
                            dockerignore: ".env", digest: digest)
        try write("#!/bin/sh\nexit 1\n", to: tools.appendingPathComponent("crane"), executable: true)
        let tool = ManagedImageTool(tools: tools, supportFolder: support, timings: .standard)
        #expect(await tool.unavailable() == nil)
        for _ in 0..<2 {
            #expect(try await tool.build(snapshot: snapshot, dockerfile: "FROM scratch", dockerignore: ".env",
                                         taskID: fixture.task, scratch: hosted.appendingPathComponent("build")) == digest)
        }
        let retained = hosted.appendingPathComponent("images/\(fixture.task.contractString)/\(digest)")
        let storedLayer = retained.appendingPathComponent("blobs/sha256/").appendingPathComponent(layer.lastPathComponent)
        try Data("corrupt".utf8).write(to: storedLayer)
        #expect(try await tool.build(snapshot: snapshot, dockerfile: "FROM scratch", dockerignore: ".env",
                                     taskID: fixture.task, scratch: hosted.appendingPathComponent("build")) == digest)
        #expect(try Data(contentsOf: storedLayer) == Data(contentsOf: layer))
        let unrelated = support.appendingPathComponent("unrelated/sentinel")
        try write("keep", to: unrelated)
        try FileManager.default.removeItem(at: retained)
        try FileManager.default.createSymbolicLink(at: retained, withDestinationURL: unrelated.deletingLastPathComponent())
        #expect(try await tool.build(snapshot: snapshot, dockerfile: "FROM scratch", dockerignore: ".env",
                                     taskID: fixture.task, scratch: hosted.appendingPathComponent("build")) == digest)
        #expect(try String(contentsOf: unrelated, encoding: .utf8) == "keep")
        #expect(try Data(contentsOf: storedLayer) == Data(contentsOf: layer))
        #expect(await tool.listImages(taskID: fixture.task) == [DockerTool.localTag(taskID: fixture.task, digest: digest)])
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: hosted.path)) == ["images"])
    }

    @Test("The private helper deploys its recorded managed image and hands the signed receipt back")
    func managedDeployDispatch() async throws {
        let fixture = try HostedRig()
        let tools = fixture.rig.toolDir
        let hosted = managedHosted(fixture)
        #expect(await hosted.perform(fixture.request(.snapshotWork)))
        let snapshot = try #require(fixture.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self))
        let context = URL(fileURLWithPath: snapshot.snapshotPath)
        let manifest = try AppManifest.read(snapshot: context)
        let (digest, _) = try writeLayout(to: tools)
        try installBuilder(in: hosted.hostedFolder, tools: tools, snapshot: context, dockerfile: AppManifest.dockerfile(for: manifest),
                            dockerignore: AppManifest.dockerignore(for: manifest), digest: digest)
        try installCrane(in: tools)
        #expect(await hosted.perform(fixture.request(.buildImage, snapshotHash: snapshot.snapshotHash)))
        let built = try #require(fixture.body(.recordImageDigest, as: RecordImageDigestRequest.self))
        #expect(built.imageDigest == digest && built.snapshotHash == snapshot.snapshotHash)
        // Before the server asks for the deploy, which it does only after
        // the owner approves the digest: no hosting token, grant or upload.
        #expect(fixture.service.requests.isEmpty && fixture.service.accountRequests.isEmpty)
        let pushed = fixture.rig.tools.state.appendingPathComponent("docker-pushed.json")
        #expect(!FileManager.default.fileExists(atPath: pushed.path))

        let request = fixture.request(.deployApp, digest: built.imageDigest)
        try #require(await hosted.perform(request))
        let start = try #require(fixture.body(.startDeploy, as: StartDeployRequest.self))
        let deploy = try #require(fixture.service.requests.first { $0.path == "/v1/deploys" })
        #expect(deploy.body?["image_digest"] == .string(digest))
        #expect(deploy.body?["grant_id"] == .string(start.grantID) && start.helperRequestID == request.id)
        let app = try #require(fixture.service.app(task: fixture.task))
        let tag = String(start.grantID.dropFirst("grant_".count)) + "-" + digest.prefix(12)
        let expected = "\(StandInHostingService.registry)/apps/\(app.appID):\(tag)"
        let pushes = try Data(contentsOf: pushed)
        #expect(try JSONDecoder().decode([String: String].self, from: pushes) == [expected: "sha256:" + digest])
        let receipt = try #require(fixture.body(.recordDeployReceipt, as: RecordDeployReceiptRequest.self)?.receipt)
        #expect(receipt.grantID == start.grantID && receipt.imageDigest == digest)
        #expect(receipt.taskID == fixture.task.contractString && receipt.actionID == fixture.action.contractString)
        #expect(receipt.workspaceID == fixture.workspace.contractString && receipt.address == app.address)
        #if canImport(CryptoKit)
        try expectValidHostingReceipt(receipt)
        #endif
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: hosted.hostedFolder.path)) == ["images"])
        #expect(fixture.dockerCalls().isEmpty)
    }

    private func managedHosted(_ fixture: HostedRig) -> HostedApps {
        var settings = fixture.rig.settings
        settings.managedImageToolsFolder = fixture.rig.toolDir
        return HostedApps(api: fixture.rig.api, hosting: fixture.service.client(),
                          settings: settings, timings: fastHosted, log: quietLog)
    }

    private func installCrane(in tools: URL) throws {
        try write(#"""
            #!/usr/bin/python3
            import json, pathlib, sys
            pushed = pathlib.Path(__file__).parent.parent / "state" / "docker-pushed.json"
            if sys.argv[1] == "push":
                layout, target = pathlib.Path(sys.argv[2]), sys.argv[3]
                descriptor, = json.loads((layout / "index.json").read_text())["manifests"]
                pushed.write_text(json.dumps({target: descriptor["digest"]}))
            elif sys.argv[1] == "digest":
                print(json.loads(pushed.read_text())[sys.argv[2]])
            else:
                sys.exit(1)
            """#, to: tools.appendingPathComponent("crane"), executable: true)
    }

    @Test("Missing or corrupt approved bytes request a fresh review before any grant, also on retry",
          arguments: [false, true], [false, true])
    func unavailableBeforeGrant(missing: Bool, startedRetry: Bool) async throws {
        let fixture = try HostedRig()
        let hosted = managedHosted(fixture)
        #expect(await hosted.perform(fixture.request(.snapshotWork)))
        let taskImages = hosted.hostedFolder.appendingPathComponent("images/\(fixture.task.contractString)")
        let (digest, layer) = try writeLayout(to: taskImages)
        try installCrane(in: fixture.rig.toolDir)
        if startedRetry {
            // Keep the earlier live app while a subsequent, started deployment fails.
            try #require(await hosted.perform(fixture.request(.deployApp, digest: digest)))
            try write("#!/bin/sh\nexit 1\n", to: fixture.rig.toolDir.appendingPathComponent("crane"), executable: true)
            #expect(!(await hosted.perform(fixture.request(.deployApp, digest: digest))))
            #expect(fixture.body(.reportDeployFailed, as: ReportDeployFailedRequest.self)?.cause == .pushFailed)
            try #require(fixture.service.app(task: fixture.task)?.state == .live)
        }
        if missing {
            try FileManager.default.removeItem(at: taskImages.appendingPathComponent(digest))
        } else {
            try Data("different bytes".utf8).write(to: layer)
        }
        let remoteRequests = fixture.service.requests.count
        let starts = fixture.rig.calls(.startDeploy).count
        let live = fixture.service.app(task: fixture.task)
        let remote = fixture.rig.tools.state.appendingPathComponent("docker-pushed.json")
        let pushed = try? Data(contentsOf: remote)
        let request = fixture.request(.deployApp, digest: digest)
        #expect(!(await hosted.perform(request)))
        let failure = try #require(fixture.body(.reportDeployFailed, as: ReportDeployFailedRequest.self))
        #expect(failure.helperRequestID == request.id && failure.cause == .approvedImageUnavailable)
        #expect(fixture.service.requests.count == remoteRequests && fixture.rig.calls(.startDeploy).count == starts)
        #expect(fixture.service.app(task: fixture.task) == live && (try? Data(contentsOf: remote)) == pushed)
        #expect(fixture.dockerCalls().isEmpty)
    }

    @Test("A changed snapshot stops the deploy as snapshot_changed even when its image is missing too")
    func changedSnapshotBeforeImage() async throws {
        let fixture = try HostedRig()
        let hosted = managedHosted(fixture)
        #expect(await hosted.perform(fixture.request(.snapshotWork)))
        try installCrane(in: fixture.rig.toolDir)
        try fixture.tamper(AppManifest.fileName, #"{"stack":"static_site"}"#)
        let digest = String(repeating: "c", count: 64)
        #expect(!(await hosted.perform(fixture.request(.deployApp, digest: digest))))
        #expect(fixture.body(.stopDeploy, as: StopDeployRequest.self)?.cause == .snapshotChanged)
        #expect(fixture.rig.calls(.reportDeployFailed).isEmpty)
        #expect(fixture.service.requests.isEmpty && fixture.rig.calls(.startDeploy).isEmpty)
    }

    @Test("A rebuild of the task waits for a running push of its retained image")
    func rebuildWaitsForPush() async throws {
        let fixture = try HostedRig()
        let tools = fixture.rig.toolDir
        let hosted = managedHosted(fixture)
        #expect(await hosted.perform(fixture.request(.snapshotWork)))
        let snapshot = try #require(fixture.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self))
        let context = URL(fileURLWithPath: snapshot.snapshotPath)
        let manifest = try AppManifest.read(snapshot: context)
        let (digest, _) = try writeLayout(to: tools)
        try installBuilder(in: hosted.hostedFolder, tools: tools, snapshot: context, dockerfile: AppManifest.dockerfile(for: manifest),
                           dockerignore: AppManifest.dockerignore(for: manifest), digest: digest)
        try installCrane(in: tools)
        #expect(await hosted.perform(fixture.request(.buildImage, snapshotHash: snapshot.snapshotHash)))
        // crane holds the push open until the test releases it.
        let started = tools.appendingPathComponent("push-started"), release = tools.appendingPathComponent("push-release")
        try write(#"""
            #!/usr/bin/python3
            import json, pathlib, sys, time
            here = pathlib.Path(__file__).parent
            pushed = here.parent / "state" / "docker-pushed.json"
            if sys.argv[1] == "push":
                (here / "push-started").touch()
                for _ in range(600):
                    if (here / "push-release").exists():
                        break
                    time.sleep(0.1)
                descriptor, = json.loads((pathlib.Path(sys.argv[2]) / "index.json").read_text())["manifests"]
                pushed.write_text(json.dumps({sys.argv[3]: descriptor["digest"]}))
            elif sys.argv[1] == "digest":
                print(json.loads(pushed.read_text())[sys.argv[2]])
            else:
                sys.exit(1)
            """#, to: tools.appendingPathComponent("crane"), executable: true)

        let deploy = Task { await hosted.perform(fixture.request(.deployApp, digest: digest)) }
        #expect(await eventually { FileManager.default.fileExists(atPath: started.path) })
        let rebuild = Task { await hosted.perform(fixture.request(.buildImage, snapshotHash: snapshot.snapshotHash)) }
        try await Task.sleep(for: .seconds(1))
        #expect(fixture.rig.calls(.recordImageDigest).count == 1, "the rebuild waits for the push")
        try Data().write(to: release)
        #expect(await deploy.value)
        #expect(await rebuild.value)
        #expect(fixture.rig.calls(.recordImageDigest).count == 2)
        #expect(fixture.rig.calls(.reportDeployFailed).isEmpty)
        #expect(fixture.body(.recordDeployReceipt, as: RecordDeployReceiptRequest.self)?.receipt.imageDigest == digest)
    }

    @Test("Loss after Start is checked at push and uploads no replacement")
    func unavailableAtPush() async throws {
        let fixture = try HostedRig()
        let hosted = managedHosted(fixture)
        #expect(await hosted.perform(fixture.request(.snapshotWork)))
        let taskImages = hosted.hostedFolder.appendingPathComponent("images/\(fixture.task.contractString)")
        let (digest, _) = try writeLayout(to: taskImages)
        let (otherDigest, _) = try writeLayout(to: taskImages, layers: 2)
        let approved = taskImages.appendingPathComponent(digest)
        let other = taskImages.appendingPathComponent(otherDigest)
        try HostedOCILayout.verify(#require(WorkSnapshot.OpenFolder.openNotLink(other)), digest: otherDigest)
        try installCrane(in: fixture.rig.toolDir)
        fixture.rig.api.script {
            $0.startDeploy = { _, _, key in
                try FileManager.default.removeItem(at: approved)
                try FileManager.default.copyItem(at: other, to: approved)
                return .completed(.object([:]), key: key.value, command: .startAction)
            }
        }
        let request = fixture.request(.deployApp, digest: digest)
        #expect(!(await hosted.perform(request)))
        let failure = try #require(fixture.body(.reportDeployFailed, as: ReportDeployFailedRequest.self))
        #expect(failure.helperRequestID == request.id && failure.cause == .approvedImageUnavailable)
        #expect(fixture.rig.calls(.startDeploy).count == 1)
        #expect(fixture.service.requests.map(\.path) == ["/v1/push-grants"])
        #expect(fixture.service.app(task: fixture.task)?.state == .reserved)
        #expect(!FileManager.default.fileExists(atPath: fixture.rig.tools.state.appendingPathComponent("docker-pushed.json").path))
        #expect(fixture.rig.calls(.recordDeployReceipt).isEmpty && fixture.dockerCalls().isEmpty)
    }

    private func installBuilder(in hosted: URL, tools: URL, snapshot: URL, dockerfile: String,
                                 dockerignore: String, digest: String) throws {
        try FileManager.default.createDirectory(at: hosted, withIntermediateDirectories: true)
        let expected = ["snapshot": snapshot.path, "dockerfile": dockerfile, "dockerignore": dockerignore]
        let binary = childBundle(tools).appendingPathComponent("Contents/MacOS/ImageBuilder")
        try write(#"""
            #!/usr/bin/python3
            import json, pathlib, shutil, sys
            snapshot, definitions, output = map(pathlib.Path, sys.argv[1:])
            here = pathlib.Path(__file__).parent
            expected = json.loads((here / "expected-build.json").read_text())
            assert str(snapshot) == expected["snapshot"]
            assert (definitions / "Dockerfile").read_text() == expected["dockerfile"]
            assert (definitions / "Dockerfile.dockerignore").read_text() == expected["dockerignore"]
            assert not output.exists()
            output.mkdir()
            digest = "\#(digest)"
            shutil.copytree(here / digest, output / "export")
            (output / "metadata.json").write_text(json.dumps({"containerimage.digest": "sha256:" + digest}))
            """#, to: binary, executable: true)
        let bin = binary.deletingLastPathComponent()
        try JSONEncoder().encode(expected).write(to: bin.appendingPathComponent("expected-build.json"))
        try FileManager.default.copyItem(at: tools.appendingPathComponent(digest), to: bin.appendingPathComponent(digest))
    }

    @Test("Only a single, local Linux ARM64 image can be retained",
          arguments: ["two manifests", "nested index", "attestation", "inline data", "external URLs",
                      "wrong size", "metadata mismatch", "amd64", "too many layers"])
    func rejectsInvalidLayout(_ issue: String) throws {
        let fixture = try HostedRig()
        let root = fixture.rig.toolDir
        let (digest, _) = try writeLayout(to: root, architecture: issue == "amd64" ? "amd64" : "arm64",
                                          layers: issue == "too many layers" ? 129 : 1)
        let layout = root.appendingPathComponent(digest)
        let indexPath = layout.appendingPathComponent("index.json")
        var index = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: indexPath)) as? [String: Any])
        var entries = try #require(index["manifests"] as? [[String: Any]])
        switch issue {
        case "two manifests": entries.append(entries[0])
        case "nested index": entries[0]["mediaType"] = "application/vnd.oci.image.index.v1+json"
        case "attestation": entries[0]["mediaType"] = "application/vnd.in-toto+json"
        case "inline data": entries[0]["data"] = "YQ=="
        case "external URLs": entries[0]["urls"] = ["https://example.invalid/manifest"]
        case "wrong size": entries[0]["size"] = 1
        default: break
        }
        index["manifests"] = entries
        try JSONSerialization.data(withJSONObject: index).write(to: indexPath)
        let folder = try #require(WorkSnapshot.OpenFolder.openNotLink(layout))
        let expected = issue == "metadata mismatch" ? String(repeating: "f", count: 64) : digest
        #expect(throws: (any Error).self) { try HostedOCILayout.verify(folder, digest: expected) }
    }


    private func writeLayout(to task: URL, architecture: String = "arm64", layers: Int = 1) throws -> (digest: String, layer: URL) {
        let media = "application/vnd.oci.image."
        let config = #"{"architecture":"\#(architecture)","os":"linux"}"#
        let layer = "stand-in layer"
        let configDigest = SHA256Hasher.hex(Data(config.utf8))
        let layerDigest = SHA256Hasher.hex(Data(layer.utf8))
        let layerEntry = #"{"mediaType":"\#(media)layer.v1.tar","digest":"sha256:\#(layerDigest)","size":\#(layer.utf8.count)}"#
        let manifest = """
            {"schemaVersion":2,"mediaType":"\(media)manifest.v1+json",
             "config":{"mediaType":"\(media)config.v1+json","digest":"sha256:\(configDigest)","size":\(config.utf8.count)},
             "layers":[\(Array(repeating: layerEntry, count: layers).joined(separator: ","))]}
            """
        let digest = SHA256Hasher.hex(Data(manifest.utf8))
        let layout = task.appendingPathComponent(digest)
        let index = """
            {"schemaVersion":2,"mediaType":"\(media)index.v1+json",
             "manifests":[{"mediaType":"\(media)manifest.v1+json","digest":"sha256:\(digest)","size":\(manifest.utf8.count)}]}
            """
        try write(#"{"imageLayoutVersion":"1.0.0"}"#, to: layout.appendingPathComponent("oci-layout"))
        try write(index, to: layout.appendingPathComponent("index.json"))
        for (name, text) in [(configDigest, config), (layerDigest, layer), (digest, manifest)] {
            try write(text, to: layout.appendingPathComponent("blobs/sha256/" + name))
        }
        return (digest, layout.appendingPathComponent("blobs/sha256/" + layerDigest))
    }
}
#endif
