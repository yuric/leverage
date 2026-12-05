#if LEVERAGE_MANAGED_IMAGE_REHEARSAL
import Foundation
import LeverageKit
import Testing

@testable import LeverageHelper

@Suite("Managed Hosted apps images")
struct ManagedHostedImageTests {
    @Test("A private helper with missing packaged image tools never falls back to Docker")
    func managedHelperDoesNotFallBack() async throws {
        let fixture = try HostedRig()
        let hosted = try configured(fixture, publicRelease: false)

        #expect(await hosted.perform(fixture.request(.snapshotWork)))
        let snapshot = try #require(fixture.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self))
        #expect(!(await hosted.perform(fixture.request(.buildImage, snapshotHash: snapshot.snapshotHash))))
        #expect(fixture.body(.reportBuildUnavailable, as: ReportBuildUnavailableRequest.self)?.cause
                == .dockerNotInstalled)
        #expect(fixture.rig.calls(.recordImageDigest).isEmpty)
        #expect(fixture.dockerCalls().isEmpty)
    }

    @Test("A public helper uses Docker even when compiled with rehearsal tools enabled")
    func publicHelperUsesDocker() async throws {
        let fixture = try HostedRig()
        for name in ["buildctl", "crane"] {
            try write("#!/bin/sh\nexit 87\n", to: fixture.rig.toolDir.appendingPathComponent(name), executable: true)
        }
        let hosted = try configured(fixture, publicRelease: true)

        #expect(hosted.imageTool is DockerTool)
        #expect(await hosted.perform(fixture.request(.snapshotWork)))
        let snapshot = try #require(fixture.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self))
        #expect(await hosted.perform(fixture.request(.buildImage, snapshotHash: snapshot.snapshotHash)))
        #expect(fixture.rig.calls(.recordImageDigest).count == 1)
        #expect(fixture.dockerArguments().contains { $0.first == "buildx" })
    }

    private func configured(_ fixture: HostedRig, publicRelease: Bool) throws -> HostedApps {
        var environment = fixture.rig.settings.environment
        environment[EnvironmentKeys.apiURL] = "http://127.0.0.1:47131"
        environment[EnvironmentKeys.supportDir] = fixture.rig.support.path
        environment[EnvironmentKeys.toolDir] = fixture.rig.toolDir.path
        let helper = fixture.rig.toolDir.appendingPathComponent("LeverageHelper")
        let configuration = try HelperConfiguration(
            environment: environment, executablePath: helper.path, publicRelease: publicRelease)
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
            test "$3" = '127.0.0.1:44123/apps/test:aaaaaaaaaaaaaaaaaaaaaaaaaa-\#(digest.prefix(12))'
            printf '%s\n' "$@" > "$(/usr/bin/dirname "$0")/crane-called"
            """#, to: fixture.rig.toolDir.appendingPathComponent("crane"), executable: true)
        let grant = PushGrant(
            grantID: "grant_" + String(repeating: "a", count: 26), imageDigest: digest, newApp: true,
            app: HostedApp(appID: "test", name: "test", address: "https://test", state: .reserved,
                           shared: false, databaseFull: false),
            registry: "127.0.0.1:44123", repository: "127.0.0.1:44123/apps/test",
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

    @Test("BuildKit receives the snapshot and definitions and retains the verified export across repeated builds")
    func buildsSnapshot() async throws {
        let fixture = try HostedRig()
        let tools = fixture.rig.toolDir
        let support = fixture.rig.support.appendingPathComponent("quote \" and comma,")
        let hosted = support.appendingPathComponent("hosted")
        let (digest, _) = try writeLayout(to: tools)
        let snapshot = tools.appendingPathComponent("snapshot")
        try write("submitted work", to: snapshot.appendingPathComponent("page"))
        try installBuildKit(in: hosted, tools: tools, snapshot: snapshot, dockerfile: "FROM scratch",
                            dockerignore: ".env", digest: digest)
        try write("#!/bin/sh\nexit 1\n", to: tools.appendingPathComponent("crane"), executable: true)
        let tool = ManagedImageTool(tools: tools, supportFolder: support, timings: .standard)
        #expect(await tool.unavailable() == nil)
        for _ in 0..<2 {
            #expect(try await tool.build(snapshot: snapshot, dockerfile: "FROM scratch", dockerignore: ".env",
                                         taskID: fixture.task, scratch: hosted.appendingPathComponent("build")) == digest)
        }
        #expect(await tool.listImages(taskID: fixture.task) == [DockerTool.localTag(taskID: fixture.task, digest: digest)])
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: hosted.path)) == ["images", "buildkit.sock"])
    }

    @Test("The private helper deploys its recorded managed image and hands the signed receipt back")
    func managedDeployDispatch() async throws {
        let fixture = try HostedRig()
        let tools = fixture.rig.toolDir
        var settings = fixture.rig.settings
        settings.managedImageToolsFolder = tools
        let hosted = HostedApps(api: fixture.rig.api, hosting: fixture.service.client(),
                                settings: settings, timings: fastHosted, log: quietLog)
        #expect(await hosted.perform(fixture.request(.snapshotWork)))
        let snapshot = try #require(fixture.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self))
        let context = URL(fileURLWithPath: snapshot.snapshotPath)
        let manifest = try AppManifest.read(snapshot: context)
        let (digest, _) = try writeLayout(to: tools)
        try installBuildKit(in: hosted.hostedFolder, tools: tools, snapshot: context, dockerfile: AppManifest.dockerfile(for: manifest),
                            dockerignore: AppManifest.dockerignore(for: manifest), digest: digest)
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
        #expect(await hosted.perform(fixture.request(.buildImage, snapshotHash: snapshot.snapshotHash)))
        let built = try #require(fixture.body(.recordImageDigest, as: RecordImageDigestRequest.self))
        #expect(built.imageDigest == digest && built.snapshotHash == snapshot.snapshotHash)
        #expect(fixture.service.requests.isEmpty)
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
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: hosted.hostedFolder.path)) == ["images", "buildkit.sock"])
        #expect(fixture.dockerCalls().isEmpty)
    }

    private func installBuildKit(in hosted: URL, tools: URL, snapshot: URL, dockerfile: String,
                                 dockerignore: String, digest: String) throws {
        try FileManager.default.createDirectory(at: hosted, withIntermediateDirectories: true)
        let socket = Process()
        socket.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        socket.currentDirectoryURL = hosted
        socket.arguments = ["-c", "import socket; socket.socket(socket.AF_UNIX).bind('buildkit.sock')"]
        try socket.run()
        socket.waitUntilExit()
        try #require(socket.terminationStatus == 0)

        let expected = ["snapshot": snapshot.path, "dockerfile": dockerfile, "dockerignore": dockerignore]
        try JSONEncoder().encode(expected).write(to: tools.appendingPathComponent("expected-build.json"))
        try write(#"""
            #!/usr/bin/python3
            import csv, json, pathlib, shutil, sys
            here = pathlib.Path(__file__).parent
            expected = json.loads((here / "expected-build.json").read_text())
            args = sys.argv[1:]
            if args[-2:] == ["debug", "workers"]:
                sys.exit(0)
            def option(key):
                return args[args.index(key) + 1]
            assert option("--opt") == "platform=linux/arm64"
            assert "context=" + expected["snapshot"] in args
            definitions = pathlib.Path(next(a[11:] for a in args if a.startswith("dockerfile=")))
            assert (definitions / "Dockerfile").read_text() == expected["dockerfile"]
            assert (definitions / "Dockerfile.dockerignore").read_text() == expected["dockerignore"]
            kind, archive, target = next(csv.reader([option("--output")]))
            assert (kind, archive) == ("type=oci", "tar=false") and target.startswith("dest=")
            digest = "\#(digest)"
            for path in (here / digest).iterdir():
                dest = pathlib.Path(target[5:]) / path.name
                if path.is_dir():
                    shutil.copytree(path, dest)
                else:
                    shutil.copyfile(path, dest)
            pathlib.Path(option("--metadata-file")).write_text(json.dumps({"containerimage.digest": "sha256:" + digest}))
            """#, to: tools.appendingPathComponent("buildctl"), executable: true)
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
