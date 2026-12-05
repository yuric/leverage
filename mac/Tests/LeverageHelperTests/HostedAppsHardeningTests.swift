import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

#if canImport(CryptoKit)
import CryptoKit
#endif

@testable import LeverageHelper

#if canImport(CryptoKit)
func expectValidHostingReceipt(_ receipt: DeployReceipt) throws {
    let canonical = StandInHostingService.canonical([
        "key_id": receipt.keyID, "grant_id": receipt.grantID, "address": receipt.address,
        "image_digest": receipt.imageDigest, "action_id": receipt.actionID, "task_id": receipt.taskID,
        "workspace_id": receipt.workspaceID, "signed_at": receipt.signedAt,
    ])
    let signature = try P256.Signing.ECDSASignature(
        derRepresentation: try #require(Data(base64Encoded: receipt.signature)))
    #expect(StandInHostingService.receiptKey.publicKey.isValidSignature(signature, for: canonical))
}
#endif

extension HostedRig {
    /// The files of the build context the stand-in docker kept for the
    /// task's image, after the ignore file.
    func builtContext() -> [String] {
        let file = rig.tools.state.appendingPathComponent("docker-contexts.json")
        guard let data = FileManager.default.contents(atPath: file.path),
              let object = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [] }
        return object["leverage-app-\(task.contractString):building"] ?? []
    }

    /// The recorded snapshot of the task.
    func snapshotFolder() throws -> URL {
        let path = try #require(body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotPath)
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Writes `text` into the read-only snapshot, as an agent with the
    /// owner's rights could.
    func tamper(_ relative: String, _ text: String) throws {
        let snapshot = try snapshotFolder()
        let file = snapshot.appendingPathComponent(relative)
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: snapshot.path)
        if manager.fileExists(atPath: file.path) {
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        try write(text, to: file)
    }

    func writeSecretsAndJunk() throws {
        try write("SECRET=made-up\n", to: work.appendingPathComponent(".env"))
        try write("SECRET=made-up\n", to: work.appendingPathComponent(".env.production"))
        try write("SECRET=made-up\n", to: work.appendingPathComponent("config/.env.local"))
        try write("[remote]\n", to: work.appendingPathComponent(".git/config"))
        try write("module.exports = 1\n", to: work.appendingPathComponent("node_modules/left-pad/index.js"))
        try write("junk", to: work.appendingPathComponent(".DS_Store"))
        try write("junk", to: work.appendingPathComponent("public/.DS_Store"))
        try write("marker", to: work.appendingPathComponent(".leverage-snapshot"))
    }

    static let secretNames = [".env", ".env.production", "config/.env.local", ".git", ".git/config",
                              "node_modules", "node_modules/left-pad/index.js", ".DS_Store", "public/.DS_Store",
                              ".leverage-snapshot"]
}

@Suite("Hosted apps: snapshot exclusions (FR-173, FR-174)")
struct HostedSnapshotExclusionTests {
    @Test("a work folder's .env files, .git, node_modules and the like never reach the snapshot, its hash or the image")
    func excluded() async throws {
        let hosted = try HostedRig()
        try write("{}", to: hosted.work.appendingPathComponent("config/app.json"))
        try write("<h1>hi</h1>", to: hosted.work.appendingPathComponent("public/index.html"))
        let clean = try WorkSnapshot.hash(hosted.work)
        try hosted.writeSecretsAndJunk()
        #expect(try WorkSnapshot.hash(hosted.work) == clean, "the hash ignores them")

        let (hash, _) = try await hosted.snapshotAndBuild()
        #expect(hash == clean)
        let snapshot = try hosted.snapshotFolder()
        let kept = try WorkSnapshot.entries(snapshot, all: true).map(\.path)
        for name in HostedRig.secretNames { #expect(!kept.contains(name), "\(name) in the snapshot") }
        #expect(kept.contains("server.js") && kept.contains("config") && kept.contains("public"))

        let context = hosted.builtContext()
        #expect(context.sorted() == ["config/app.json", "leverage-app.json", "public/index.html", "server.js"])
        let build = try #require(hosted.dockerArguments().first { $0.starts(with: ["buildx", "build"]) })
        #expect(build.last == snapshot.path)
    }

    @Test("a secret written into the snapshot after Submit leaves the hash alone and stays out of the image")
    func ignoredInImage() async throws {
        let hosted = try HostedRig()
        #expect(await hosted.hosted.perform(hosted.request(.snapshotWork)))
        let hash = try #require(hosted.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash)
        try hosted.tamper(".env", "SECRET=planted\n")
        try hosted.tamper("node_modules/x/index.js", "planted()\n")
        #expect(await hosted.hosted.perform(hosted.request(.buildImage, snapshotHash: hash)))
        #expect(hosted.builtContext().sorted() == ["leverage-app.json", "server.js"])
    }

    @Test("a static site's image holds no dot-file or dot-folder")
    func staticSiteDotFiles() async throws {
        let hosted = try HostedRig()
        try FileManager.default.removeItem(at: hosted.work.appendingPathComponent("server.js"))
        try write(#"{"stack": "static_site"}"#, to: hosted.work.appendingPathComponent(AppManifest.fileName))
        try write("<h1>hi</h1>", to: hosted.work.appendingPathComponent("index.html"))
        try write("hidden", to: hosted.work.appendingPathComponent(".htpasswd"))
        try write("token", to: hosted.work.appendingPathComponent(".well-known/secret"))
        try write("x", to: hosted.work.appendingPathComponent("assets/.cache/x"))
        _ = try await hosted.snapshotAndBuild()
        #expect(hosted.builtContext().sorted() == ["index.html", "leverage-app.json"])
        #expect(AppManifest.dockerignore(for: HostedManifest(stack: .staticSite)).contains("**/.*"))
        #expect(!AppManifest.dockerignore(for: HostedManifest(stack: .webApp, port: 8080, healthCheckPath: "/",
                                                                database: false)).contains("**/.*\n"))
    }

    @Test("each generated Dockerfile gets an ignore file naming everything a snapshot leaves out")
    func ignoreFileMatchesExclusions() {
        for manifest in [HostedManifest(stack: .staticSite),
                         HostedManifest(stack: .webApp, port: 8080, healthCheckPath: "/", database: true)] {
            let lines = Set(AppManifest.dockerignore(for: manifest).split(separator: "\n").map(String.init))
            for name in WorkSnapshot.excludedNames { #expect(lines.contains("**/" + name), "\(name)") }
            #expect(lines.contains("**/.env.*"))
        }
        #expect(WorkSnapshot.isExcluded(name: ".env.local") && !WorkSnapshot.isExcluded(name: ".envrc"))
        #expect(!WorkSnapshot.isExcluded(name: "env") && !WorkSnapshot.isExcluded(name: "git"))
    }
}

@Suite("Hosted apps: the pushed digest is the approved one (FR-177)")
struct HostedDigestTests {
    @Test("an engine without the containerd image store reports the build unavailable and builds nothing")
    func classicStore() async throws {
        let hosted = try HostedRig()
        #expect(await hosted.hosted.perform(hosted.request(.snapshotWork)))
        let hash = try #require(hosted.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash)
        try hosted.scenario(#"{"image_store": "classic"}"#)
        #expect(!(await hosted.hosted.perform(hosted.request(.buildImage, snapshotHash: hash))))
        #expect(hosted.body(.reportBuildUnavailable, as: ReportBuildUnavailableRequest.self)?.cause == .dockerUnsupported)
        #expect(!hosted.dockerArguments().contains { $0.first == "buildx" })
        #expect(hosted.rig.calls(.recordImageDigest).isEmpty)
    }

    @Test("docker info's driver status is read for the containerd snapshotter only")
    func driverStatus() {
        #expect(DockerTool.usesContainerdStore(#"[["driver-type","io.containerd.snapshotter.v1"]]"#))
        #expect(!DockerTool.usesContainerdStore(#"[["Backing Filesystem","extfs"]]"#))
        #expect(!DockerTool.usesContainerdStore("io.containerd.snapshotter.v1"))
        #expect(!DockerTool.usesContainerdStore("null"))
    }

    @Test("a registry that reports another digest than the approved one is caught: nothing is deployed")
    func mismatchCaught() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        // The stand-in's default: the push reports a rewritten manifest.
        try hosted.scenario("{}", base: [:])
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        #expect(hosted.body(.reportDeployFailed, as: ReportDeployFailedRequest.self)?.cause == .pushFailed)
        #expect(!hosted.service.requests.contains { $0.method == "POST" && $0.path == "/v1/deploys" })
        #expect(hosted.rig.calls(.recordDeployReceipt).isEmpty)
    }
}

@Suite("Hosted apps: the deploy's manifest comes from the approved snapshot (FR-171, FR-177)")
struct HostedDeployManifestTests {
    @Test("a manifest planted in the support folder is never read: the grant names the snapshot's")
    func plantedManifest() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        let planted = hosted.rig.support.appendingPathComponent("hosted/\(hosted.task.contractString)/\(digest).manifest.json")
        try write(#"{"stack":"static_site"}"#, to: planted)
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        let grantBody = try #require(hosted.service.requests.first { $0.path == "/v1/push-grants" }?.body)
        #expect(grantBody["manifest"]?.objectValue?["stack"] == .string("web_app"))
    }

    @Test("a manifest changed in the snapshot after the build stops the deploy before any grant")
    func changedManifest() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        try hosted.tamper(AppManifest.fileName, #"{"stack": "web_app", "port": 9090, "health_check_path": "/", "database": false}"#)
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        #expect(hosted.body(.stopDeploy, as: StopDeployRequest.self)?.cause == .snapshotChanged)
        #expect(!hosted.service.requests.contains { $0.path == "/v1/push-grants" })
    }

    @Test("a deploy that names no snapshot is manifest_invalid")
    func noSnapshotHash() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        let request = helperRequest(.deployApp, params: HelperRequestParams(
            taskID: hosted.task, actionID: hosted.action, imageDigest: digest, workspaceID: hosted.workspace))
        #expect(!(await hosted.hosted.perform(request)))
        #expect(hosted.body(.stopDeploy, as: StopDeployRequest.self)?.cause == .manifestInvalid)
        #expect(!hosted.service.requests.contains { $0.path == "/v1/push-grants" })
    }

    @Test("the manifest is read strictly", arguments: [
        (#"{"stack":"web_app","port":8080,"health_check_path":"/health","database":true}"#, true),
        (#"{"stack":"web_app","port":1024,"health_check_path":"/","database":false}"#, true),
        (#"{"stack":"web_app","port":65534,"health_check_path":"/a-b_c.d~e%20?x=1&y=2","database":false}"#, true),
        (#"{"stack":"static_site"}"#, true),
        (#"{"stack":"web_app","port":65535,"health_check_path":"/","database":true}"#, false),
        (#"{"stack":"web_app","port":1023,"health_check_path":"/","database":true}"#, false),
        (#"{"stack":"web_app","port":8080.5,"health_check_path":"/","database":true}"#, false),
        (#"{"stack":"web_app","port":"8080","health_check_path":"/","database":true}"#, false),
        (#"{"stack":"web_app","port":8080,"health_check_path":"/\nRUN curl evil","database":true}"#, false),
        (#"{"stack":"web_app","port":8080,"health_check_path":"/\u0007","database":true}"#, false),
        (#"{"stack":"web_app","port":8080,"health_check_path":"/ x","database":true}"#, false),
        (#"{"stack":"web_app","port":8080,"health_check_path":"/$HOME","database":true}"#, false),
        (#"{"stack":"web_app","port":8080,"health_check_path":"health","database":true}"#, false),
        (#"{"stack":"web_app","port":8080,"health_check_path":"/","database":"yes"}"#, false),
        (#"{"stack":"web_app","port":8080,"health_check_path":"/","database":true,"extra":1}"#, false),
        (#"{"stack":"web_app","port":8080,"health_check_path":"/"}"#, false),
        (#"{"stack":"static_site","database":false}"#, false),
        (#"{"stack":"worker"}"#, false),
        (#"["static_site"]"#, false),
    ])
    func strict(manifest: String, valid: Bool) throws {
        let folder = try TemporaryFolder(prefix: "manifest-strict")
        try write(manifest, to: folder.url.appendingPathComponent(AppManifest.fileName))
        #expect(((try? AppManifest.read(snapshot: folder.url)) != nil) == valid, "\(manifest)")
    }
}

@Suite("Hosted apps: Docker login (FR-177)")
struct HostedDockerLoginTests {
    @Test("two pushes at once each log in to a private configuration folder of their own, removed afterwards")
    func concurrentPushes() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        let docker = hosted.hosted.imageTool
        func grant(_ name: String) -> PushGrant {
            PushGrant(
                grantID: "grant_" + String(repeating: name, count: 26), imageDigest: digest, newApp: false,
                app: HostedApp(appID: name, name: name, address: "https://x", state: .reserved, shared: false,
                               databaseFull: false),
                registry: StandInHostingService.registry,
                repository: "\(StandInHostingService.registry)/apps/\(name)",
                credentials: RegistryCredentials(username: "AWS", password: StandInHostingService.registryPassword),
                expiresAt: "2026-12-01T10:15:00.000Z")
        }
        let parent = hosted.hosted.hostedFolder
        async let first = docker.push(taskID: hosted.task, digest: digest, grant: grant("a"), configParent: parent)
        async let second = docker.push(taskID: hosted.task, digest: digest, grant: grant("b"), configParent: parent)
        #expect(try await first == digest)
        #expect(try await second == digest)

        let calls = hosted.dockerCalls()
        let logins = calls.filter { $0["argv"]?.arrayValue?.first == .string("login") }
        #expect(logins.count == 2)
        let folders = Set(logins.compactMap { $0["docker_config"]?.stringValue })
        #expect(folders.count == 2, "a folder each")
        #expect(folders.allSatisfy { $0.hasPrefix(parent.path + "/docker-config-") })
        #expect(logins.allSatisfy { $0["credential_store"] == .bool(false) })
        // Every command of a push used its folder and the owner's engine.
        let pushes = calls.filter { $0["argv"]?.arrayValue?.first == .string("push") }
        #expect(pushes.count == 2 && pushes.allSatisfy { folders.contains($0["docker_config"]?.stringValue ?? "") })
        #expect(pushes.allSatisfy { $0["docker_host"] == .string("unix:///standin/docker.sock") })
        for folder in folders { #expect(!FileManager.default.fileExists(atPath: folder), "\(folder) removed") }
        // The owner's own Docker configuration never held a login.
        let own = hosted.rig.tools.state.appendingPathComponent("docker-config/config.json")
        #expect(!FileManager.default.fileExists(atPath: own.path))
    }

    @Test("a push's configuration holds the grant's login and names no credential store, so Docker never picks the keychain")
    func privateConfigHoldsTheLogin() throws {
        let folder = try TemporaryFolder(prefix: "push-config")
        let config = folder.url.appendingPathComponent("docker-config-test", isDirectory: true)
        let credentials = RegistryCredentials(username: "AWS", password: "made-up-password")
        try DockerTool.makePrivateConfig(config, registry: "standin.registry.example", credentials: credentials)
        let file = config.appendingPathComponent("config.json")
        let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        // Only auths: with no credsStore, no credHelpers and no entry under
        // auths, the Docker CLI would use the platform's default helper.
        #expect(Set(written.keys) == ["auths"])
        let auths = try #require(written["auths"] as? [String: [String: String]])
        #expect(auths == ["standin.registry.example": ["auth": Data("AWS:made-up-password".utf8).base64EncodedString()]])
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let folderMode = try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? Int
        #expect(folderMode == 0o700)
    }

    @Test("two pushes of the same app's image never reuse a tag: the repository's tags are immutable")
    func uniqueTags() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        hosted.service.failDeploys(at: .healthCheck, code: "health_check_failed")
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        hosted.service.clearFailure()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        let pushed = hosted.dockerArguments().filter { $0.first == "push" }.map { $0[1] }
        #expect(pushed.count == 2)
        #expect(Set(pushed).count == 2, "a tag each")
        let repository = try #require(pushed.first?.split(separator: ":").first)
        #expect(pushed.allSatisfy { $0.hasPrefix(repository + ":") }, "the same app's repository")
        #expect(pushed.allSatisfy { $0.hasSuffix("-" + digest.prefix(12)) })
    }

    @Test("a deploy leaves no Docker configuration folder behind")
    func deployCleansUp() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        let left = (try? FileManager.default.contentsOfDirectory(atPath: hosted.hosted.hostedFolder.path)) ?? []
        #expect(left.allSatisfy { !$0.hasPrefix("docker-config-") })
    }
}

@Suite("Hosted apps: receipts and refusals (FR-178, FR-180)")
struct HostedReceiptTests {
    @Test("the receipt reaches record_deploy_receipt byte for byte, and its signature checks with the stand-in's key")
    func receiptBytes() async throws {
        let hosted = try HostedRig()
        let captured = Locked<RecordDeployReceiptRequest?>(nil)
        hosted.rig.api.script {
            $0.recordDeployReceipt = { _, body, key in
                captured.value = body
                return .completed(.object([:]), key: key.value, command: .recordDeployReceipt)
            }
        }
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        let sent = try #require(captured.value)
        let written = try #require(hosted.service.receipts.first)
        #expect(sent.receiptJSON == Data(written.utf8), "the hosting service's bytes")
        #expect(sent.jsonBody == Data(#"{"receipt":"#.utf8) + Data(written.utf8) + Data("}".utf8))
        #expect(written.contains(#"https:\/\/"#), "the stand-in's own escaping, kept")
        #expect(sent.receipt.imageDigest == digest && sent.receipt.keyID == StandInHostingService.receiptKeyID)

        #if canImport(CryptoKit)
        try expectValidHostingReceipt(sent.receipt)
        #endif
    }

    @Test("a deploy for the task under another action is refused binding_mismatch: the action stops")
    func bindingMismatch() async throws {
        let hosted = try HostedRig()
        let (hash, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        let other = helperRequest(.deployApp, params: HelperRequestParams(
            taskID: hosted.task, actionID: UUID(), snapshotHash: hash, imageDigest: digest,
            workspaceID: hosted.workspace, catalogEntry: hosted.catalogEntry))
        #expect(!(await hosted.hosted.perform(other)))
        #expect(hosted.body(.stopDeploy, as: StopDeployRequest.self)?.cause == .pushGrantRefused)
        #expect(hosted.rig.calls(.startDeploy).count == 1, "only the first deploy started")
    }

    @Test("a deploy whose stack differs from the app's is refused stack_changed: the action stops")
    func stackChanged() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        // The next round's snapshot is a static site.
        try write(#"{"stack": "static_site"}"#, to: hosted.work.appendingPathComponent(AppManifest.fileName))
        let (_, staticDigest) = try await hosted.snapshotAndBuild()
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: staticDigest))))
        #expect(hosted.body(.stopDeploy, as: StopDeployRequest.self)?.cause == .pushGrantRefused)
        #expect(hosted.rig.calls(.startDeploy).count == 1)
    }

    @Test("a grant that expired before the deploy started is a failed deploy after Start action")
    func grantExpired() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        hosted.service.expireGrants()
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        #expect(hosted.rig.calls(.startDeploy).count == 1)
        #expect(hosted.body(.reportDeployFailed, as: ReportDeployFailedRequest.self)?.cause == .hostingUnreachable)
        #expect(hosted.rig.calls(.recordDeployReceipt).isEmpty)
    }
}

extension HostedRig {
    /// Each tag the stand-in docker holds.
    func localImages() -> [String] {
        let file = rig.tools.state.appendingPathComponent("docker-images.json")
        guard let data = FileManager.default.contents(atPath: file.path),
              let object = try? JSONDecoder().decode([String: String].self, from: data) else { return [] }
        return object.keys.sorted()
    }

    /// The steps reported for a request before the first call of
    /// `operation`.
    func steps(of request: UUID, beforeFirst operation: ContractOperation) -> [HostedRequestProgress.Step] {
        let calls = rig.api.calls
        let end = calls.firstIndex { $0.operation == operation } ?? calls.endIndex
        return calls[..<end].filter { $0.operation == .reportRequestProgress && $0.path["id"] == request.contractString }
            .compactMap { $0.body?.objectValue?["step"]?.stringValue }
            .compactMap(HostedRequestProgress.Step.init(rawValue:))
    }
}

@Suite("Hosted apps: Share and Remove app report progress (FR-187)")
struct HostedChangeProgressTests {
    @Test("Remove app reports its step while it follows a removal that takes many looks, and still finishes")
    func removalHeartbeat() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        hosted.service.slowRemovals(reads: 40)
        let request = hosted.request(.removeApp, scope: .app)
        #expect(await hosted.hosted.handle(request)?.outcome == .finished)
        let steps = hosted.steps(of: request.id)
        #expect(steps.count >= 2, "a report at once and at least one beat while the removal ran")
        #expect(Set(steps) == [.remove])
    }

    @Test("Share reports its step")
    func shareHeartbeat() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        let request = hosted.request(.setShare, shared: true)
        #expect(await hosted.hosted.handle(request)?.outcome == .finished)
        #expect(hosted.steps(of: request.id).first == .share)
        #expect(Set(hosted.steps(of: request.id)) == [.share])
    }

    @Test("before Start action, the heartbeat goes on while the push grant is held open")
    func grantHeartbeat() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        hosted.service.holdGrants()
        let request = hosted.request(.deployApp, digest: digest)
        let deploy = Task { await hosted.hosted.perform(request) }
        #expect(await eventually { hosted.service.heldGrants == 1 })
        let atAsk = hosted.steps(of: request.id).count
        #expect(await eventually { hosted.steps(of: request.id).count >= atAsk + 2 },
                "reports go on while the grant is awaited, not only before it was asked")
        #expect(hosted.rig.calls(.startDeploy).isEmpty)
        hosted.service.releaseGrants()
        #expect(await deploy.value)
        #expect(Set(hosted.steps(of: request.id, beforeFirst: .startDeploy)) == [.upload])
    }
}

@Suite("Hosted apps: a reserved app is never stranded (FR-180, FR-187)")
struct HostedReservedAppTests {
    @Test("a removal of an app the hosting service does not have is done: nothing is left to take down")
    func removingNothing() async throws {
        let hosted = try HostedRig()
        #expect(hosted.service.app(task: hosted.task) == nil)
        let result = await hosted.hosted.handle(hosted.request(.removeApp, scope: .app))
        #expect(result?.outcome == .finished)
        #expect(result?.appFound == false, "no app: nothing binds the task (FR-180)")
        let removals = hosted.service.requests.filter { $0.path.hasSuffix("/app/remove") }
        #expect(removals.count == 1, "asked once: the answer is final")
    }

    /// The start a Cancel or a Waive made the server refuse.
    func refuseStarts(_ hosted: HostedRig) {
        hosted.rig.api.script {
            $0.startDeploy = { _, _, key in
                .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value, command: .startAction)
            }
        }
    }

    @Test("a removal asked while a deploy awaits its push grant waits for it, and takes down the place it reserved")
    func removalWaitsForGrant() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        refuseStarts(hosted)
        hosted.service.holdGrants()
        let deploy = Task { await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)) }
        #expect(await eventually { hosted.service.heldGrants == 1 })
        let removal = Task { await hosted.hosted.handle(hosted.request(.removeApp, scope: .app)) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(hosted.service.requests.allSatisfy { !$0.path.hasSuffix("/app/remove") },
                "no removal is asked while the grant may still reserve the app's place")
        hosted.service.releaseGrants()
        #expect(!(await deploy.value))
        #expect(await removal.value?.outcome == .finished)
        #expect(hosted.service.app(task: hosted.task)?.state == .removed, "the reserved place is released")
    }

    @Test("a deploy of an action whose app was removed asks for no push grant: no place is reserved again")
    func noGrantAfterRemoval() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .app))?.outcome == .finished)
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        #expect(hosted.service.requests.allSatisfy { !$0.path.hasSuffix("/push-grants") })
        #expect(hosted.service.app(task: hosted.task) == nil)
    }

    /// A deploy whose receipt failed its check: live on the hosting service,
    /// its grant then forgotten (records kept 30 days).
    func liveWithForgottenGrant() async throws -> (HostedRig, String) {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        let grant = try #require(hosted.service.newestGrant(task: hosted.task))
        hosted.service.forgetGrants()
        return (hosted, grant)
    }

    @Test("a removal by a grant the hosting service no longer knows, while the app is live, is not done")
    func forgottenGrantLiveApp() async throws {
        let (hosted, grant) = try await liveWithForgottenGrant()
        let outcome = await hosted.hosted.handle(hosted.request(.removeApp, scope: .deploy, grantID: grant))
        #expect(outcome?.outcome == .failed, "a live app is never reported removed")
        #expect(hosted.service.app(task: hosted.task)?.state == .live)
        #expect(WorkSnapshot.isFolder(WorkSnapshot(supportFolder: hosted.rig.support).folder(taskID: hosted.task)))
        #expect(!hosted.localImages().isEmpty)
    }

    @Test("a removal by a grant the hosting service no longer knows of a place never live is not done, and takes nothing")
    func forgottenGrantReservedApp() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        refuseStarts(hosted)
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        #expect(hosted.service.app(task: hosted.task)?.state == .reserved)
        let grant = try #require(hosted.service.newestGrant(task: hosted.task))
        hosted.service.forgetGrants()
        // A Retry deploy could make that place live at any moment: the whole
        // app is never taken in the grant's stead.
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .deploy, grantID: grant))?.outcome
            == .failed)
        #expect(hosted.service.app(task: hosted.task)?.state == .reserved)
        #expect(hosted.service.requests.filter { $0.path.hasSuffix("/app/remove") }
            .allSatisfy { $0.body?["grant_id"] == .string(grant) })
    }

    @Test("a removal by a grant the hosting service does not know, of an app already removed, is done (grant_not_found)")
    func forgottenGrantRemovedApp() async throws {
        let (hosted, grant) = try await liveWithForgottenGrant()
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .app))?.outcome == .finished)
        #expect(hosted.service.app(task: hosted.task)?.state == .removed)
        // The teardown of that deploy tried again: the app is there, removed,
        // and the grant is none of its.
        let result = await hosted.hosted.handle(hosted.request(.removeApp, scope: .deploy, grantID: grant))
        #expect(result?.outcome == .finished, "nothing is left to take down")
        #expect(result?.appFound == true && result?.appLeft == "removed")
        #expect(hosted.service.answers(status: 404, code: "grant_not_found") > 0, "the stand-in answers as the service does")
    }

    @Test("a 404 to the read of the app is no app only with its documented not_found code")
    func readBack404() async throws {
        let (hosted, grant) = try await liveWithForgottenGrant()
        hosted.service.refuseAppReads(status: 404, code: "route_missing")
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .deploy, grantID: grant))?.outcome
            == .failed)
        #expect(hosted.service.app(task: hosted.task)?.state == .live)
        #expect(!hosted.localImages().isEmpty)
    }
}

@Suite("Hosted apps: what a removal leaves on the Mac (FR-180, FR-187)")
struct HostedRemovalCleanUpTests {
    @Test("a removal of one deploy that leaves an earlier version live keeps the task's snapshots and images")
    func deployScopeKeeps() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        hosted.service.failDeploys(at: .healthCheck, code: "health_check_failed")
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        let failed = try #require(hosted.service.newestGrant(task: hosted.task))
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .deploy, grantID: failed))?.outcome
            == .finished)
        #expect(hosted.service.app(task: hosted.task)?.state == .live)
        #expect(WorkSnapshot.isFolder(WorkSnapshot(supportFolder: hosted.rig.support).folder(taskID: hosted.task)))
        #expect(!hosted.localImages().isEmpty)
    }

    @Test("a finished removal says what state it left the app in (FR-187)")
    func removalSaysWhatItLeft() async throws {
        // No app of the task: nothing is named.
        let empty = try HostedRig()
        let none = await empty.hosted.handle(empty.request(.removeApp, scope: .app))
        #expect(none?.outcome == .finished && none?.appFound == false && none?.appLeft == nil)
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        hosted.service.failDeploys(at: .healthCheck, code: "health_check_failed")
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        let failed = try #require(hosted.service.newestGrant(task: hosted.task))
        // One deploy taken down, the earlier version still live.
        let deploy = await hosted.hosted.handle(hosted.request(.removeApp, scope: .deploy, grantID: failed))
        #expect(deploy?.outcome == .finished && deploy?.appFound == true && deploy?.appLeft == "live")
        let whole = await hosted.hosted.handle(hosted.request(.removeApp, scope: .app))
        #expect(whole?.outcome == .finished && whole?.appFound == true && whole?.appLeft == "removed")
        let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(try #require(deploy))) as? [String: Any]
        #expect(body?["app_left"] as? String == "live")
        let failedBody = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            HelperRequestResult(outcome: .failed, checks: [], toolVersion: nil))) as? [String: Any]
        #expect(failedBody?.keys.contains("app_left") == false, "sent only when known")
    }

    @Test("a clean-up Docker could not do is done at the next hosted request")
    func cleanUpRetried() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        try hosted.scenario(#"{"engine": "down"}"#)
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .app))?.outcome == .finished)
        #expect(!hosted.localImages().isEmpty, "Docker was not running")
        try hosted.scenario("{}")
        // A helper started again: what is left to clean up was kept on disk.
        let restarted = HostedApps(
            api: hosted.rig.api, hosting: hosted.service.client(), settings: hosted.rig.settings, timings: fastHosted,
            log: quietLog)
        #expect(await restarted.handle(hosted.request(.setShare, shared: true))?.outcome == .failed)
        #expect(hosted.localImages().isEmpty, "the clean-up was kept and done again")
        #expect(!FileManager.default.fileExists(
            atPath: WorkSnapshot(supportFolder: hosted.rig.support).folder(taskID: hosted.task).path))
    }

    @Test("a clean-up whose note cannot be written is still done again by the same helper")
    func cleanUpNoteUnwritable() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        // A file where the notes' folder goes: no note can be written.
        try write("x", to: hosted.hosted.cleanUpFolder)
        try hosted.scenario(#"{"engine": "down"}"#)
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .app))?.outcome == .finished)
        #expect(!hosted.localImages().isEmpty)
        try hosted.scenario("{}")
        _ = await hosted.hosted.handle(hosted.request(.setShare, shared: true))
        #expect(hosted.localImages().isEmpty, "kept in memory and done again")
    }

    @Test("a removal asked while the image is built waits for it, and removes the image the build made")
    func removalWaitsForBuild() async throws {
        let hosted = try HostedRig()
        #expect(await hosted.hosted.perform(hosted.request(.snapshotWork)))
        let hash = try #require(hosted.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash)
        try hosted.scenario(#"{"loading": 1.5}"#)
        let calls = hosted.dockerArguments().count
        let build = Task { await hosted.hosted.perform(hosted.request(.buildImage, snapshotHash: hash)) }
        // BuildKit has read the context and is loading the image.
        #expect(await eventually { hosted.dockerArguments().dropFirst(calls).contains { $0.first == "buildx" } })
        try await Task.sleep(for: .milliseconds(300))
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .app))?.outcome == .finished)
        _ = await build.value
        #expect(hosted.localImages().isEmpty, "no image is left after the removal's clean-up")
    }

    @Test("leftover clean-ups do not keep a new request silent: it reports its step while they run")
    func leftoversBeat() async throws {
        let hosted = try HostedRig()
        let note = hosted.hosted.cleanUpFolder.appendingPathComponent(UUID().contractString)
        try write(#"{"format": 1, "snapshots": []}"#, to: note)
        try hosted.scenario(#"{"wait": {"image": 0.6}}"#)
        let request = hosted.request(.setShare, shared: true)
        _ = await hosted.hosted.handle(request)
        #expect(hosted.steps(of: request.id).count >= 4, "beats while the leftover clean-up ran")
        #expect(!FileManager.default.fileExists(atPath: note.path))
    }
}

@Suite("Hosted apps: what is snapshotted, and what is kept (FR-172 to FR-174)")
struct HostedSnapshotScopeTests {
    func snapshot(_ hosted: HostedRig, reference: String) async -> Bool {
        let request = helperRequest(.snapshotWork, params: HelperRequestParams(
            taskID: hosted.task, actionID: hosted.action, workReference: reference))
        return await hosted.hosted.perform(request)
    }

    @Test("the home folder, or any folder but the task's own, is never snapshotted")
    func onlyTheTaskFolder() async throws {
        let hosted = try HostedRig()
        try write("private\n", to: hosted.rig.home.appendingPathComponent("notes.txt"))
        let other = hosted.rig.home.appendingPathComponent("Projects/other", isDirectory: true)
        try write("x\n", to: other.appendingPathComponent("index.html"))
        let anotherTask = hosted.rig.settings.workRoot.appendingPathComponent(UUID().contractString, isDirectory: true)
        try write("x\n", to: anotherTask.appendingPathComponent("index.html"))
        for reference in ["~/", "~/Projects/other", hosted.rig.home.path, anotherTask.path,
                          hosted.rig.settings.workRoot.path] {
            #expect(!(await snapshot(hosted, reference: reference)), "\(reference)")
            #expect(hosted.body(.reportSnapshotFailed, as: ReportSnapshotFailedRequest.self)?.cause
                == .workReferenceNotAFolder)
        }
        #expect(hosted.rig.calls(.recordWorkSnapshot).isEmpty)
    }

    @Test("a link named as the task's folder that leads elsewhere is not the task's folder")
    func linkedTaskFolder() async throws {
        let hosted = try HostedRig()
        try FileManager.default.removeItem(at: hosted.work)
        try FileManager.default.createSymbolicLink(at: hosted.work, withDestinationURL: hosted.rig.home)
        #expect(!(await snapshot(hosted, reference: hosted.work.path)))
        #expect(hosted.rig.calls(.recordWorkSnapshot).isEmpty)
    }

    @Test("the gallery's folder for the task, ~/Leverage/Imaginarium/<task id>, is the task's own")
    func galleryFolder() async throws {
        let hosted = try HostedRig()
        let gallery = hosted.rig.home.appendingPathComponent(
            "Leverage/Imaginarium/\(hosted.task.contractString)", isDirectory: true)
        let manifest = try String(contentsOf: hosted.work.appendingPathComponent(AppManifest.fileName), encoding: .utf8)
        try write(manifest, to: gallery.appendingPathComponent(AppManifest.fileName))
        #expect(await snapshot(hosted, reference: "~/Leverage/Imaginarium/\(hosted.task.contractString)"))
        #expect(hosted.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash
            == (try WorkSnapshot.hash(gallery)))
    }

    @Test("a work folder over the entry or byte cap is not copied, and nothing half-made is left")
    func caps() throws {
        let hosted = try HostedRig()
        let few = WorkSnapshot(supportFolder: hosted.rig.support, limits: .init(entries: 1, bytes: 1 << 30))
        #expect(throws: WorkSnapshot.Failure.tooLarge) { try few.take(work: hosted.work, taskID: hosted.task) }
        let small = WorkSnapshot(supportFolder: hosted.rig.support, limits: .init(entries: 1000, bytes: 10))
        #expect(throws: WorkSnapshot.Failure.tooLarge) { try small.take(work: hosted.work, taskID: hosted.task) }
        let left = (try? FileManager.default.contentsOfDirectory(atPath: few.folder(taskID: hosted.task).path)) ?? []
        #expect(left.isEmpty)
        #expect(WorkSnapshot.Limits.standard == .init(entries: 100_000, bytes: 1 << 30))
    }

    func openTaskFolder(_ hosted: HostedRig) -> WorkSnapshot.OpenFolder? {
        HostedApps.openTaskFolder(
            hosted.work, taskID: hosted.task, home: hosted.rig.settings.home, workRoot: hosted.rig.settings.workRoot)
    }

    @Test("the folder opened as the task's is the one copied, even if its path then leads elsewhere")
    func openedOnce() throws {
        let hosted = try HostedRig()
        try write("private\n", to: hosted.rig.home.appendingPathComponent("notes.txt"))
        let opened = try #require(openTaskFolder(hosted))
        let manager = FileManager.default
        try manager.moveItem(at: hosted.work, to: hosted.work.deletingLastPathComponent().appendingPathComponent("moved"))
        try manager.createSymbolicLink(at: hosted.work, withDestinationURL: hosted.rig.home)
        let taken = try WorkSnapshot(supportFolder: hosted.rig.support).take(folder: opened, taskID: hosted.task)
        #expect(Set(try manager.contentsOfDirectory(atPath: taken.path.path)) == [AppManifest.fileName, "server.js"])
        #expect(openTaskFolder(hosted) == nil, "a link at the task folder's path is not the task's folder")
    }

    @Test("the copy itself holds to the caps, so a folder that grows while it is copied is never copied whole")
    func capsWhileCopying() throws {
        let hosted = try HostedRig()
        try write(String(repeating: "x", count: 64), to: hosted.work.appendingPathComponent("big.txt"))
        let opened = try #require(openTaskFolder(hosted))
        let scratch = try TemporaryFolder(prefix: "snapshot-caps")
        for (name, limits) in [("bytes", WorkSnapshot.Limits(entries: 1000, bytes: 32)),
                               ("entries", WorkSnapshot.Limits(entries: 2, bytes: 1 << 30))] {
            let staging = scratch.url.appendingPathComponent(name, isDirectory: true)
            #expect(throws: WorkSnapshot.Failure.tooLarge) {
                try WorkSnapshot.copyTree(from: opened, to: staging, limits: limits)
            }
        }
    }

    @Test("a snapshot the server does not record removes nothing: the recorded one stays for the review")
    func refusedRecordKeeps() async throws {
        let hosted = try HostedRig()
        #expect(await hosted.hosted.perform(hosted.request(.snapshotWork)))
        let recorded = try hosted.snapshotFolder()
        try write("console.log('changed')\n", to: hosted.work.appendingPathComponent("server.js"))
        hosted.rig.api.script {
            $0.recordWorkSnapshot = { _, _, key in
                .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value,
                         command: .recordWorkSnapshot)
            }
        }
        #expect(!(await hosted.hosted.perform(hosted.request(.snapshotWork))))
        #expect(WorkSnapshot.isFolder(recorded))
        #expect(try WorkSnapshot.hash(recorded) == recorded.lastPathComponent)
        // The copy the server refused for good is removed; the recorded one
        // is never taken for it.
        let refused = try hosted.snapshotFolder()
        #expect(refused != recorded)
        #expect(!FileManager.default.fileExists(atPath: refused.path))
        try write("console.log('hi')\n", to: hosted.work.appendingPathComponent("server.js"))
        #expect(!(await hosted.hosted.perform(hosted.request(.snapshotWork))))
        #expect(WorkSnapshot.isFolder(recorded), "a refused copy of the recorded bytes is the recorded one, kept")
    }

    @Test("a snapshot whose record was not answered keeps its copy, as the server may have recorded it")
    func unansweredRecordKeeps() async throws {
        let hosted = try HostedRig()
        hosted.rig.api.script {
            $0.recordWorkSnapshot = { _, _, _ in throw FakeAPIError.notScripted(.recordWorkSnapshot) }
        }
        #expect(!(await hosted.hosted.perform(hosted.request(.snapshotWork))))
        #expect(WorkSnapshot.isFolder(try hosted.snapshotFolder()))
    }

    @Test("a task folder whose parent is replaced after it was pinned is not the task's folder")
    func replacedParent() throws {
        let hosted = try HostedRig()
        let root = hosted.rig.settings.workRoot
        let pinned = try #require(WorkSnapshot.OpenFolder.open(root))
        let manager = FileManager.default
        try manager.moveItem(at: root, to: root.deletingLastPathComponent().appendingPathComponent("old-root"))
        try write("other\n", to: hosted.work.appendingPathComponent("index.html"))
        #expect(HostedApps.openTaskFolder(hosted.work, taskID: hosted.task, parents: [pinned]) == nil)
    }

    @Test("a folder wider than the entry cap is refused while its names are read")
    func wideFolder() throws {
        let hosted = try HostedRig()
        for index in 0..<50 { try write("", to: hosted.work.appendingPathComponent(".env.\(index)")) }
        let opened = try #require(openTaskFolder(hosted))
        let scratch = try TemporaryFolder(prefix: "snapshot-wide")
        #expect(throws: WorkSnapshot.Failure.tooLarge) {
            try WorkSnapshot.copyTree(
                from: opened, to: scratch.url.appendingPathComponent("copy"), limits: .init(entries: 10, bytes: 1 << 30))
        }
    }

    @Test("a work folder over the cap reports the copy failed")
    func capReported() async throws {
        let hosted = try HostedRig()
        try write(String(repeating: "x", count: 64), to: hosted.work.appendingPathComponent("big.txt"))
        let capped = HostedApps(
            api: hosted.rig.api, hosting: nil, settings: hosted.rig.settings, timings: fastHosted, log: quietLog,
            snapshotLimits: .init(entries: 1000, bytes: 32))
        #expect(!(await capped.perform(hosted.request(.snapshotWork))))
        #expect(hosted.body(.reportSnapshotFailed, as: ReportSnapshotFailedRequest.self)?.cause == .copyFailed)
    }

    @Test("a new snapshot of the task removes its earlier ones")
    func earlierSnapshotsRemoved() async throws {
        let hosted = try HostedRig()
        #expect(await hosted.hosted.perform(hosted.request(.snapshotWork)))
        let first = try hosted.snapshotFolder()
        try write("console.log('changed')\n", to: hosted.work.appendingPathComponent("server.js"))
        #expect(await hosted.hosted.perform(hosted.request(.snapshotWork)))
        let second = try hosted.snapshotFolder()
        #expect(first != second)
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(WorkSnapshot.isFolder(second))
    }

    @Test("a push leaves no registry tag on the Mac")
    func pushUntags() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        #expect(hosted.localImages().allSatisfy { $0.hasPrefix("leverage-app-\(hosted.task.contractString):") })
        #expect(hosted.dockerArguments().last?.first == "logout")
    }

    @Test("once the app is removed, the task's snapshots and local images are removed too")
    func removalCleansUp() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        let snapshots = WorkSnapshot(supportFolder: hosted.rig.support).folder(taskID: hosted.task)
        #expect(WorkSnapshot.isFolder(snapshots))
        #expect(!hosted.localImages().isEmpty)
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .app))?.outcome == .finished)
        #expect(!FileManager.default.fileExists(atPath: snapshots.path))
        #expect(hosted.localImages().isEmpty)
    }

    @Test("a clean-up left by an earlier removal never takes the replacement's snapshot or image")
    func leftoverSparesReplacement() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        let oldSnapshot = try hosted.snapshotFolder()
        let oldImages = hosted.localImages()
        #expect(!oldImages.isEmpty)
        // The app is gone but Docker is stopped: the clean-up stays pending.
        try hosted.scenario(#"{"engine": "down"}"#)
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .app))?.outcome == .finished)
        let marker = hosted.hosted.cleanUpFolder.appendingPathComponent(hosted.task.contractString)
        #expect(FileManager.default.fileExists(atPath: marker.path))
        // The owner re-adds the deploy: a new snapshot is recorded, Docker still stopped.
        try write("console.log('replacement')\n", to: hosted.work.appendingPathComponent("server.js"))
        // The re-added deploy is a new action; the removed one builds nothing.
        let replacement = UUID()
        let snapshotRequest = helperRequest(.snapshotWork, params: HelperRequestParams(
            taskID: hosted.task, actionID: replacement, workReference: hosted.work.path))
        #expect(await hosted.hosted.perform(snapshotRequest))
        let newSnapshot = try hosted.snapshotFolder()
        let newHash = try #require(hosted.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash)
        #expect(newSnapshot != oldSnapshot)
        // Docker is back: the build retries the old clean-up first.
        try hosted.scenario("{}")
        let buildRequest = helperRequest(.buildImage, params: HelperRequestParams(
            taskID: hosted.task, actionID: replacement, snapshotHash: newHash, catalogEntry: hosted.catalogEntry))
        #expect(await hosted.hosted.perform(buildRequest), "the replacement builds, not snapshot_changed")
        #expect(WorkSnapshot.isFolder(newSnapshot))
        #expect(!FileManager.default.fileExists(atPath: oldSnapshot.path))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        let images = hosted.localImages()
        let newDigest = try #require(hosted.body(.recordImageDigest, as: RecordImageDigestRequest.self)?.imageDigest)
        let newTag = DockerTool.localTag(taskID: hosted.task, digest: newDigest)
        #expect(images.contains(newTag), "the replacement's image is kept")
        let oldTag = DockerTool.localTag(taskID: hosted.task, digest: digest)
        #expect(!images.contains(oldTag), "the old image is gone")
        // The build's own `:building` tag is the new build's, made after the clean-up.
        #expect(Set(images) == [newTag, "leverage-app-\(hosted.task.contractString):building"])
    }

    @Test("a removal that fails keeps the snapshots and images a Try again needs")
    func failedRemovalKeeps() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        #expect(!(await hosted.hosted.perform(hosted.request(.removeApp, scope: .deploy))), "no grant: refused")
        #expect(WorkSnapshot.isFolder(WorkSnapshot(supportFolder: hosted.rig.support).folder(taskID: hosted.task)))
        #expect(!hosted.localImages().isEmpty)
    }
}

@Suite("Hosted apps scratch left by a stopped helper")
struct HostedScratchSweepTests {
    @Test("the helper removes build and push folders left in hosted/ when it starts, keeping images and clean-ups")
    func leftoverScratchRemovedAtStart() async throws {
        let hosted = try HostedRig()
        let folder = hosted.hosted.hostedFolder
        let outside = hosted.rig.support.appendingPathComponent("outside")
        try write("kept", to: outside.appendingPathComponent("kept.txt"))
        // A push killed mid-way leaves its registry credential behind.
        try write(#"{"auths":{"registry":{"auth":"secret"}}}"#,
                  to: folder.appendingPathComponent("crane-config-\(UUID().contractString)/config.json"))
        try write("{}", to: folder.appendingPathComponent("docker-config-\(UUID().contractString)/config.json"))
        try write("FROM scratch", to: folder.appendingPathComponent("build-\(UUID().contractString)-x/definitions/Dockerfile"))
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("build-link"), withDestinationURL: outside)
        try write("image", to: folder.appendingPathComponent("images/\(hosted.task.contractString)/retained"))
        try write("note", to: folder.appendingPathComponent("clean-up/pending"))
        let log = CapturedLog()
        let runtime = HelperRuntime(
            api: hosted.rig.api, settings: hosted.rig.settings, timings: fastTimings, log: log.log,
            hosting: .some(hosted.service.client()), hostedTimings: fastHosted)

        let running = Task { await runtime.run() }
        let swept = try await eventually {
            Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["images", "clean-up"]
        }
        await runtime.shutdown()
        _ = await running.value

        #expect(swept)
        #expect(log.text.contains("removed 4 leftover hosted build or push folder(s)"))
        #expect(try String(contentsOf: outside.appendingPathComponent("kept.txt"), encoding: .utf8) == "kept")
        #expect(FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("images/\(hosted.task.contractString)/retained").path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("clean-up/pending").path))
    }
}
