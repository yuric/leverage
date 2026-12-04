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
        let tag = DockerTool.localTag(taskID: fixture.task, digest: digest)
        #expect(await tool.listImages(taskID: fixture.task) == [tag])
        #expect(!(await tool.removeImages(tags: [tag], taskID: UUID())))
        #expect(await tool.removeImages(tags: [tag], taskID: fixture.task))
        #expect(await tool.listImages(taskID: fixture.task) == [])
    }

    private func writeLayout(to task: URL) throws -> (digest: String, layer: URL) {
        let media = "application/vnd.oci.image."
        let config = #"{"architecture":"arm64","os":"linux"}"#
        let layer = "stand-in layer"
        let configDigest = SHA256Hasher.hex(Data(config.utf8))
        let layerDigest = SHA256Hasher.hex(Data(layer.utf8))
        let manifest = """
            {"schemaVersion":2,"mediaType":"\(media)manifest.v1+json",
             "config":{"mediaType":"\(media)config.v1+json","digest":"sha256:\(configDigest)","size":\(config.utf8.count)},
             "layers":[{"mediaType":"\(media)layer.v1.tar","digest":"sha256:\(layerDigest)","size":\(layer.utf8.count)}]}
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
