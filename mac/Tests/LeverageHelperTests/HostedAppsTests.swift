import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

/// Timings short enough for a test.
let fastHosted = HostedTimings(
    dockerCheck: Patience.scaled(.seconds(30)), buildLimit: Patience.scaled(.seconds(60)),
    pushLimit: Patience.scaled(.seconds(60)), lookEvery: .milliseconds(10),
    followAtMost: Patience.scaled(.seconds(30)), hostingAttempts: 5, hostingPause: .milliseconds(10),
    heartbeatEvery: .milliseconds(50))

/// One Hosted apps test: the helper's rig with the stand-in `docker` in its
/// tool folder, a stand-in hosting service, and a task whose work folder
/// holds a manifest.
final class HostedRig: @unchecked Sendable {
    let rig: HelperRig
    let service: StandInHostingService
    let task = UUID()
    let action = UUID()
    let workspace = UUID()
    let catalogEntry = HostedCatalogEntry(id: "pocket-to-do", version: 1, shortName: "pocket-to-do")

    init(session: String? = StandInHostingService.session, hasHosting: Bool = true) throws {
        rig = try HelperRig(prefix: "hosted-test")
        service = StandInHostingService(dockerState: rig.tools.state)
        hosted = HostedApps(
            api: rig.api,
            hosting: hasHosting ? GatedHostingClient(service: service, base: service.client(session: session)) : nil,
            settings: rig.settings,
            timings: fastHosted, log: quietLog)
        let manifest = #"{"stack": "web_app", "port": 8080, "health_check_path": "/health", "database": true}"#
        try write(manifest + "\n", to: work.appendingPathComponent(AppManifest.fileName))
        try write("console.log('hi')\n", to: work.appendingPathComponent("server.js"))
        try scenario("{}")
    }

    /// What every scenario of the stand-in docker starts from: an engine
    /// with the containerd image store, whose push reports the digest the
    /// build made.
    static let baseScenario: [String: JSONValue] = ["push_digest": .string("built")]

    deinit { WorkSnapshot.remove(rig.support.appendingPathComponent("snapshots")) }

    var work: URL { rig.settings.workRoot.appendingPathComponent(task.contractString, isDirectory: true) }

    /// One helper's Hosted apps, as the helper keeps one: requests made of
    /// it at once share what it knows of each task.
    let hosted: HostedApps

    /// The stand-in docker's scenario: `json`'s keys over `baseScenario`'s.
    func scenario(_ json: String, base: [String: JSONValue] = HostedRig.baseScenario) throws {
        let given = try JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8))
        let merged = base.merging(given) { _, new in new }
        try FileManager.default.createDirectory(at: rig.tools.state, withIntermediateDirectories: true)
        try JSONEncoder().encode(merged).write(to: rig.tools.state.appendingPathComponent("docker.json"))
    }

    /// Each line of the stand-in docker's call log.
    func dockerCalls() -> [[String: JSONValue]] {
        let file = rig.tools.state.appendingPathComponent("docker-calls.jsonl")
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap {
            try? JSONDecoder().decode([String: JSONValue].self, from: Data($0.utf8))
        }
    }

    func dockerArguments() -> [[String]] {
        dockerCalls().map { call in
            if case .array(let values)? = call["argv"] {
                return values.compactMap { if case .string(let text) = $0 { text } else { nil } }
            }
            return []
        }
    }

    func request(
        _ kind: HelperRequestKind, snapshotHash: String? = nil, digest: String? = nil, shared: Bool? = nil,
        scope: RemoveAppScope? = nil, grantID: String? = nil, shareSequence: Int? = nil,
        prefix: String? = nil, renameSequence: Int? = nil
    ) -> HelperRequest {
        // A deploy names the approved snapshot, as the server sends it.
        let hash = snapshotHash
            ?? (kind == .deployApp ? body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash : nil)
        return helperRequest(kind, params: HelperRequestParams(
            taskID: task, actionID: action, snapshotHash: hash, imageDigest: digest,
            workspaceID: kind == .snapshotWork || kind == .buildImage ? nil : workspace, shared: shared,
            catalogEntry: kind == .buildImage || kind == .deployApp ? catalogEntry : nil,
            grantID: grantID, scope: kind == .removeApp ? (scope ?? .app) : nil,
            workReference: kind == .snapshotWork ? work.path : nil, shareSequence: shareSequence,
            renameSequence: renameSequence, prefix: prefix))
    }

    /// The steps reported for a request, in order.
    func steps(of request: UUID) -> [HostedRequestProgress.Step] {
        rig.api.calls.filter { $0.operation == .reportRequestProgress && $0.path["id"] == request.contractString }
            .compactMap { $0.body?.objectValue?["step"]?.stringValue }
            .compactMap(HostedRequestProgress.Step.init(rawValue:))
    }

    func body<Model: Decodable>(_ operation: ContractOperation, as type: Model.Type) -> Model? {
        rig.calls(operation).last?.body.flatMap { body in
            (try? LeverageJSON.encoder().encode(body)).flatMap { try? LeverageJSON.decoder().decode(Model.self, from: $0) }
        }
    }

    /// Snapshot and build, answering the hash and the digest.
    func snapshotAndBuild() async throws -> (hash: String, digest: String) {
        let snapshot = request(.snapshotWork)
        #expect(await hosted.perform(snapshot))
        let hash = try #require(body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash)
        #expect(await hosted.perform(request(.buildImage, snapshotHash: hash)))
        let digest = try #require(body(.recordImageDigest, as: RecordImageDigestRequest.self)?.imageDigest)
        return (hash, digest)
    }
}

@Suite("Hosted apps: snapshot and build (FR-173 to FR-175)")
struct HostedSnapshotBuildTests {
    @Test("snapshot_work records the snapshot's hash and path, naming the request")
    func recordsSnapshot() async throws {
        let hosted = try HostedRig()
        let request = hosted.request(.snapshotWork)
        #expect(await hosted.hosted.perform(request))
        let call = try #require(hosted.rig.calls(.recordWorkSnapshot).last)
        #expect(call.path["id"] == hosted.task.contractString)
        let body = try #require(hosted.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self))
        #expect(body.helperRequestID == request.id)
        #expect(body.snapshotHash == (try WorkSnapshot.hash(hosted.work)))
        #expect(body.snapshotPath == WorkSnapshot(supportFolder: hosted.rig.support)
            .location(taskID: hosted.task, hash: body.snapshotHash).path)
        #expect(hosted.rig.calls(.reportSnapshotFailed).isEmpty)
    }

    @Test("a task with no work folder reports the snapshot failed: not a folder")
    func missingFolder() async throws {
        let hosted = try HostedRig()
        try FileManager.default.removeItem(at: hosted.work)
        #expect(!(await hosted.hosted.perform(hosted.request(.snapshotWork))))
        #expect(hosted.body(.reportSnapshotFailed, as: ReportSnapshotFailedRequest.self)?.cause == .workReferenceNotAFolder)
        #expect(hosted.rig.calls(.recordWorkSnapshot).isEmpty)
    }

    @Test("build_image builds one linux/arm64 image without attestations and records buildx's manifest digest")
    func builds() async throws {
        let hosted = try HostedRig()
        let (hash, digest) = try await hosted.snapshotAndBuild()
        let body = try #require(hosted.body(.recordImageDigest, as: RecordImageDigestRequest.self))
        #expect(body.snapshotHash == hash)
        #expect(hosted.rig.calls(.recordImageDigest).last?.path["id"] == hosted.action.contractString)
        let build = try #require(hosted.dockerArguments().first { $0.starts(with: ["buildx", "build"]) })
        for flag in ["--platform", "linux/arm64", "--provenance=false", "--sbom=false", "--load", "--metadata-file"] {
            #expect(build.contains(flag), "\(flag)")
        }
        #expect(build.last == WorkSnapshot(supportFolder: hosted.rig.support).location(taskID: hosted.task, hash: hash).path)
        #expect(digest != String(repeating: "0", count: 64), "never the config digest")
        #expect(hosted.dockerArguments().contains(["tag", "leverage-app-\(hosted.task.contractString):building",
                                                  DockerTool.localTag(taskID: hosted.task, digest: digest)]))
        #expect(hosted.rig.calls(.stopDeploy).isEmpty)
    }

    @Test("a snapshot changed after Submit is never built: the action stops with snapshot_changed")
    func snapshotChanged() async throws {
        let hosted = try HostedRig()
        #expect(await hosted.hosted.perform(hosted.request(.snapshotWork)))
        let recorded = try #require(hosted.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self))
        // An agent with the owner's rights makes the copy writable and edits it.
        let file = URL(fileURLWithPath: recorded.snapshotPath).appendingPathComponent("server.js")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: recorded.snapshotPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try Data("evil()\n".utf8).write(to: file)
        #expect(!(await hosted.hosted.perform(hosted.request(.buildImage, snapshotHash: recorded.snapshotHash))))
        #expect(hosted.body(.stopDeploy, as: StopDeployRequest.self)?.cause == .snapshotChanged)
        #expect(!hosted.dockerArguments().contains { $0.starts(with: ["buildx"]) })
        #expect(hosted.rig.calls(.recordImageDigest).isEmpty)
    }

    @Test("a hash with no snapshot is a changed snapshot")
    func noSnapshot() async throws {
        let hosted = try HostedRig()
        let made = String(repeating: "e", count: 64)
        #expect(!(await hosted.hosted.perform(hosted.request(.buildImage, snapshotHash: made))))
        #expect(hosted.body(.stopDeploy, as: StopDeployRequest.self)?.cause == .snapshotChanged)
    }

    @Test("Docker not running and Docker not installed each report the build unavailable with its cause")
    func dockerUnavailable() async throws {
        let down = try HostedRig()
        #expect(await down.hosted.perform(down.request(.snapshotWork)))
        let hash = try #require(down.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash)
        try down.scenario(#"{"engine": "down"}"#)
        #expect(!(await down.hosted.perform(down.request(.buildImage, snapshotHash: hash))))
        #expect(down.body(.reportBuildUnavailable, as: ReportBuildUnavailableRequest.self)?.cause == .dockerNotRunning)
        #expect(down.rig.calls(.stopDeploy).isEmpty)

        let missing = try HostedRig()
        try FileManager.default.removeItem(at: missing.rig.tools.docker)
        #expect(!(await missing.hosted.perform(missing.request(.buildImage, snapshotHash: hash))))
        #expect(missing.body(.reportBuildUnavailable, as: ReportBuildUnavailableRequest.self)?.cause == .dockerNotInstalled)
    }

    @Test("a failed build stops the action with build_failed")
    func buildFails() async throws {
        let hosted = try HostedRig()
        #expect(await hosted.hosted.perform(hosted.request(.snapshotWork)))
        let hash = try #require(hosted.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash)
        try hosted.scenario(#"{"build": "fail"}"#)
        #expect(!(await hosted.hosted.perform(hosted.request(.buildImage, snapshotHash: hash))))
        #expect(hosted.body(.stopDeploy, as: StopDeployRequest.self)?.cause == .buildFailed)
    }

    @Test("a missing or invalid manifest stops the action with manifest_invalid",
          arguments: [nil, #"{"stack": "web_app", "port": 80}"#, #"{"stack": "static_site", "port": 8080}"#, "not json"])
    func badManifest(manifest: String?) async throws {
        let hosted = try HostedRig()
        let file = hosted.work.appendingPathComponent(AppManifest.fileName)
        if let manifest { try write(manifest, to: file) } else { try FileManager.default.removeItem(at: file) }
        #expect(await hosted.hosted.perform(hosted.request(.snapshotWork)))
        let hash = try #require(hosted.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash)
        #expect(!(await hosted.hosted.perform(hosted.request(.buildImage, snapshotHash: hash))))
        #expect(hosted.body(.stopDeploy, as: StopDeployRequest.self)?.cause == .manifestInvalid)
    }

    @Test("a static site's manifest gives a Dockerfile that puts the files under /site/")
    func staticSite() throws {
        let folder = try TemporaryFolder(prefix: "manifest")
        try write(#"{"stack": "static_site"}"#, to: folder.url.appendingPathComponent(AppManifest.fileName))
        let manifest = try AppManifest.read(snapshot: folder.url)
        #expect(manifest == HostedManifest(stack: .staticSite))
        #expect(AppManifest.dockerfile(for: manifest).contains("COPY . /site/"))
    }

    @Test("docker push's digest line is read; anything else is not a digest")
    func pushOutput() {
        let hex = String(repeating: "a", count: 64)
        #expect(DockerTool.pushedDigest("x: Pushed\nlatest: digest: sha256:\(hex) size: 1570\n") == hex)
        #expect(DockerTool.pushedDigest("latest: digest: sha256:abc size: 1") == nil)
        #expect(DockerTool.bareDigest("sha256:" + hex) == hex && DockerTool.bareDigest(hex.uppercased()) == nil)
    }
}

@Suite("Hosted apps: deploy, Share and Remove app (FR-177 to FR-180, FR-187)")
struct HostedDeployTests {
    @Test("deploy_app asks a grant, starts with its ID, pushes, deploys and records the receipt verbatim")
    func deploys() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        let request = hosted.request(.deployApp, digest: digest)
        #expect(await hosted.hosted.perform(request))

        let grantCall = try #require(hosted.service.requests.first { $0.path == "/v1/push-grants" })
        let minted = try #require(hosted.service.hostingTokens.first)
        #expect(hosted.service.hostingTokens.count == 1)
        #expect(grantCall.authorization == "Bearer \(minted)")
        #expect(minted != StandInHostingService.session)
        #expect(hosted.service.requests.allSatisfy { $0.authorization == "Bearer \(minted)" })
        #expect(hosted.service.requests.allSatisfy { !($0.authorization ?? "").contains(StandInHostingService.session) })
        #expect(hosted.service.accountRequests.allSatisfy { $0.authorization == "Bearer \(StandInHostingService.session)" })
        let grantBody = try #require(grantCall.body)
        #expect(grantBody["image_digest"] == .string(digest))
        #expect(grantBody["task_id"] == .string(hosted.task.contractString))
        #expect(grantBody["action_id"] == .string(hosted.action.contractString))
        #expect(grantBody["workspace_id"] == .string(hosted.workspace.contractString))
        #expect(grantBody["catalog_entry"] == .object([
            "id": .string("pocket-to-do"), "version": .number(1), "short_name": .string("pocket-to-do"),
        ]))
        #expect(grantBody["manifest"] == .object([
            "stack": .string("web_app"), "port": .number(8080), "health_check_path": .string("/health"),
            "database": .bool(true),
        ]))
        let app = try #require(hosted.service.app(task: hosted.task))
        #expect(app.name.hasPrefix("pocket-to-do-") && app.state == .live)

        let start = try #require(hosted.body(.startDeploy, as: StartDeployRequest.self))
        #expect(start.helperRequestID == request.id && start.grantID.hasPrefix("grant_"))
        let receipt = try #require(hosted.body(.recordDeployReceipt, as: RecordDeployReceiptRequest.self)?.receipt)
        #expect(receipt.grantID == start.grantID && receipt.imageDigest == digest)
        #expect(receipt.signedAt == "2026-12-01T10:05:40.125Z", "the hosting service's text, unchanged")
        #expect(receipt.address == app.address)

        // Order: grant, Start action, push, then the deploy and the receipt.
        let order = hosted.rig.api.calls.map(\.operation).filter {
            [.startDeploy, .recordDeployReceipt, .reportDeployFailed, .stopDeploy].contains($0)
        }
        #expect(order == [.startDeploy, .recordDeployReceipt])
        let reads = hosted.service.requests.filter { $0.path.hasPrefix("/v1/deploys/") }
        #expect(reads.count >= 8, "followed step by step")

        // The registry password only ever went on login's standard input,
        // and Docker was logged out after the push.
        let calls = hosted.dockerCalls()
        let login = try #require(calls.first { $0["argv"]?.arrayValue?.first == .string("login") })
        #expect(login["stdin_bytes"] == .number(Double(StandInHostingService.registryPassword.utf8.count)))
        #expect(!hosted.dockerArguments().joined().contains(StandInHostingService.registryPassword))
        #expect(!hosted.rig.everythingSent().contains(StandInHostingService.registryPassword))
        #expect(hosted.dockerArguments().last?.first == "logout")
    }

    @Test("a deploy with no catalog entry still names it null")
    func noCatalogEntry() async throws {
        let hosted = try HostedRig()
        let (hash, digest) = try await hosted.snapshotAndBuild()
        let request = helperRequest(.deployApp, params: HelperRequestParams(
            taskID: hosted.task, actionID: hosted.action, snapshotHash: hash, imageDigest: digest,
            workspaceID: hosted.workspace))
        #expect(await hosted.hosted.perform(request))
        let grantBody = try #require(hosted.service.requests.first { $0.path == "/v1/push-grants" }?.body)
        #expect(grantBody["catalog_entry"] == .null)
        #expect(hosted.service.app(task: hosted.task)?.name.hasPrefix("app-") == true)
    }

    @Test("a refused push grant stops the action before Start action",
          arguments: [(403, "app_limit_reached"), (409, "app_removed"), (401, "session_invalid")])
    func grantRefused(status: Int, code: String) async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        hosted.service.refuseGrants(status: status, code: code)
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        #expect(hosted.body(.stopDeploy, as: StopDeployRequest.self)?.cause == .pushGrantRefused)
        #expect(hosted.rig.calls(.startDeploy).isEmpty)
        #expect(!hosted.dockerArguments().contains { $0.first == "push" })
    }

    @Test("a grant that binds another digest than the approved one stops the action before Start action and uploads nothing")
    func grantForAnotherDigest() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        let other = String(repeating: digest.first == "b" ? "c" : "b", count: 64)
        hosted.service.grantFor(digest: other)
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        let asked = try #require(hosted.service.requests.first { $0.path == "/v1/push-grants" }?.body)
        #expect(asked["image_digest"] == .string(digest), "the helper asks for the approved digest")
        #expect(hosted.body(.stopDeploy, as: StopDeployRequest.self)?.cause == .pushGrantRefused)
        #expect(hosted.rig.calls(.startDeploy).isEmpty)
        #expect(!hosted.dockerArguments().contains { ["login", "push"].contains($0.first ?? "") })
        #expect(!hosted.service.requests.contains { $0.path == "/v1/deploys" })
        #expect(hosted.rig.calls(.recordDeployReceipt).isEmpty)
    }

    @Test("a deploy the hosting service refuses as digest_mismatch is a failed push, and no receipt is recorded")
    func deployRefusedForDigest() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        hosted.service.refuseDeploys(status: 409, code: "digest_mismatch")
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        #expect(hosted.service.answers(status: 409, code: "digest_mismatch") == 1, "asked once, not again")
        #expect(hosted.body(.reportDeployFailed, as: ReportDeployFailedRequest.self)?.cause == .pushFailed)
        #expect(hosted.rig.calls(.recordDeployReceipt).isEmpty)
        #expect(!hosted.service.requests.contains { $0.path.hasPrefix("/v1/deploys/") })
    }

    @Test("with no hosted session, or no hosting service, nothing is asked and the action stops")
    func noSession() async throws {
        for hosted in [try HostedRig(session: nil), try HostedRig(hasHosting: false)] {
            let (_, digest) = try await hosted.snapshotAndBuild()
            #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
            #expect(hosted.body(.stopDeploy, as: StopDeployRequest.self)?.cause == .pushGrantRefused)
            #expect(hosted.service.requests.allSatisfy { $0.path != "/v1/push-grants" || $0.authorization == nil })
        }
    }

    @Test("a push that fails, or reports another digest, is a failed deploy after Start action",
          arguments: [#"{"push": "fail"}"#, #"{"push_digest": "other"}"#, #"{"login": "fail"}"#])
    func pushFails(scenario: String) async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        try hosted.scenario(scenario)
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        #expect(hosted.rig.calls(.startDeploy).count == 1)
        #expect(hosted.body(.reportDeployFailed, as: ReportDeployFailedRequest.self)?.cause == .pushFailed)
        #expect(hosted.rig.calls(.recordDeployReceipt).isEmpty)
    }

    @Test("a failed deploy reports the cause hosting-api.md's table maps its code to", arguments: [
        (HostedDeploy.Step.healthCheck, "health_check_failed", DeployFailureCause?.some(.healthCheckFailed)),
        (.migrate, "migration_failed", .healthCheckFailed),
        (.database, "database_failed", .hostingUnreachable),
        (.image, "image_invalid", .pushFailed),
        (.function, "superseded", nil),
    ])
    func deployFails(step: HostedDeploy.Step, code: String, cause: DeployFailureCause?) async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        hosted.service.failDeploys(at: step, code: code)
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        #expect(hosted.body(.reportDeployFailed, as: ReportDeployFailedRequest.self)?.cause == cause)
        #expect(hosted.rig.calls(.reportDeployFailed).count == (cause == nil ? 0 : 1))
        #expect(hosted.rig.calls(.recordDeployReceipt).isEmpty)
    }

    @Test("the hosting service answering 503 is asked again with backoff")
    func retriesUnavailable() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        hosted.service.answerUnavailable(times: 3)
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        #expect(hosted.service.requests.filter { $0.path == "/v1/push-grants" }.count == 4)
    }

    @Test("Try again deploys the same digest under a new grant, and the second deploy goes live too")
    func retryDeploy() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        hosted.service.failDeploys(at: .healthCheck, code: "health_check_failed")
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        #expect(hosted.body(.reportDeployFailed, as: ReportDeployFailedRequest.self)?.cause == .healthCheckFailed)
        hosted.service.clearFailure()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        let starts = hosted.rig.calls(.startDeploy).compactMap { call in
            call.body?.objectValue?["grant_id"]
        }
        #expect(starts.count == 2 && starts[0] != starts[1])
        #expect(hosted.service.app(task: hosted.task)?.state == .live)
    }

    @Test("set_share sets Share on the app with the hosted session")
    func share() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        #expect(await hosted.hosted.perform(hosted.request(.setShare, shared: true)))
        #expect(hosted.service.app(task: hosted.task)?.shared == true)
        #expect(await hosted.hosted.perform(hosted.request(.setShare, shared: false)))
        #expect(hosted.service.app(task: hosted.task)?.shared == false)
        hosted.service.refuseShare(status: 409, code: "app_not_live")
        #expect(!(await hosted.hosted.perform(hosted.request(.setShare, shared: true))))
        // A Share the hosting service refused answers failed, which opens Live app change failed (FR-187).
        #expect(await hosted.hosted.handle(hosted.request(.setShare, shared: true))?.outcome == .failed)
    }

    /// D138 (FR-187): the hosting service refuses a Share whose change
    /// sequence is not greater than the last it applied, so the helper
    /// sends the sequence the server gave the request, and none for a
    /// request that carries none, as a server from before it queues.
    @Test("set_share sends the request's change sequence to the hosting service")
    func shareSequence() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        #expect(await hosted.hosted.perform(hosted.request(.setShare, shared: true, shareSequence: 1_764_000_000_000_001)))
        #expect(await hosted.hosted.perform(hosted.request(.setShare, shared: false)))
        #expect(hosted.service.shareSequences == [.number(1_764_000_000_000_001), nil])
    }

    @Test("remove_app with scope app takes the whole app, asking again every look until it is done")
    func remove() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        let request = hosted.request(.removeApp, scope: .app)
        let result = await hosted.hosted.handle(request)
        #expect(result?.outcome == .finished, "Remove app answers a result")
        #expect(result?.appFound == true, "the hosting service had the app: it was bound (FR-180)")
        let removals = hosted.service.requests.filter { $0.path.hasSuffix("/app/remove") }
        #expect(removals.count == 2)
        #expect(removals.first?.body?["grant_id"] == .null)
        #expect(hosted.service.app(task: hosted.task)?.state == .removed)
    }

    @Test("remove_app with scope deploy names the waived deploy's grant; without one it removes nothing")
    func removeDeploy() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        let grant = try #require(hosted.body(.startDeploy, as: StartDeployRequest.self)?.grantID)
        #expect(!(await hosted.hosted.perform(hosted.request(.removeApp, scope: .deploy))))
        #expect(hosted.service.requests.allSatisfy { !$0.path.hasSuffix("/app/remove") })
        #expect(await hosted.hosted.perform(hosted.request(.removeApp, scope: .deploy, grantID: grant)))
        let removal = try #require(hosted.service.requests.first { $0.path.hasSuffix("/app/remove") })
        #expect(removal.body?["grant_id"] == .string(grant))
    }

    /// A live app, and the server refusing every progress report of the
    /// requests in `ended`, as it does for one the timer ended.
    func liveApp(ended: Locked<Set<UUID>>) async throws -> HostedRig {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        hosted.rig.api.script {
            $0.reportHostedProgress = { id, _, key in
                ended.value.contains(id)
                    ? .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value,
                               command: .reportRequestProgress)
                    : .completed(.object([:]), key: key.value, command: .reportRequestProgress)
            }
        }
        return hosted
    }

    @Test("a Share on the server has ended never reaches the hosting service, before or after a Make private (FR-187)")
    func endedShareIsNotMade() async throws {
        let ended = Locked<Set<UUID>>([])
        let hosted = try await liveApp(ended: ended)
        let shareOn = hosted.request(.setShare, shared: true)
        _ = ended.update { $0.insert(shareOn.id) }
        // The ended Share on is worked before the Make private.
        #expect(await hosted.hosted.handle(shareOn)?.outcome == .failed, "its end is still reported")
        #expect(hosted.service.shareCalls.isEmpty)
        #expect(await hosted.hosted.handle(hosted.request(.setShare, shared: false))?.outcome == .finished)
        // And once more after it: the app stays private.
        #expect(await hosted.hosted.handle(shareOn)?.outcome == .failed)
        #expect(hosted.service.shareCalls == [false])
        #expect(hosted.service.app(task: hosted.task)?.shared == false)
    }

    @Test("a Share is not made when the server cannot be asked whether it is still wanted")
    func shareNeedsTheServersWord() async throws {
        let hosted = try await liveApp(ended: Locked<Set<UUID>>([]))
        hosted.rig.api.script { $0.reportHostedProgress = { _, _, _ in throw URLError(.notConnectedToInternet) } }
        #expect(!(await hosted.hosted.perform(hosted.request(.setShare, shared: true))))
        #expect(hosted.service.shareCalls.isEmpty)
    }

    @Test("a removal the server has ended, or cannot be asked about, never reaches the hosting service (FR-187)")
    func endedRemovalIsNotMade() async throws {
        let ended = Locked<Set<UUID>>([])
        let hosted = try await liveApp(ended: ended)
        let removal = hosted.request(.removeApp, scope: .app)
        _ = ended.update { $0.insert(removal.id) }
        #expect(await hosted.hosted.handle(removal)?.outcome == .failed, "its end is still reported")
        #expect(hosted.service.removalCalls == 0)
        #expect(hosted.service.app(task: hosted.task)?.state == .live)
        hosted.rig.api.script { $0.reportHostedProgress = { _, _, _ in throw URLError(.notConnectedToInternet) } }
        #expect(await hosted.hosted.handle(hosted.request(.removeApp, scope: .app))?.outcome == .failed)
        #expect(hosted.service.removalCalls == 0, "no answer is not the server's word")
        #expect(WorkSnapshot.isFolder(hosted.snapshotsFolder), "and nothing of the task is cleaned up")
    }

    @Test("a Share waits for the task's turn, and asks the server only then")
    func shareTakesItsTurn() async throws {
        let ended = Locked<Set<UUID>>([])
        let hosted = try await liveApp(ended: ended)
        let shareOn = hosted.request(.setShare, shared: true)
        await hosted.hosted.tasks.begin(hosted.task)
        let working = Task { await hosted.hosted.setShare(shareOn) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(hosted.service.shareCalls.isEmpty, "another request of the task has the turn")
        // The timer ends it while it waits: it is asked for at its turn, and not made.
        _ = ended.update { $0.insert(shareOn.id) }
        await hosted.hosted.tasks.end(hosted.task)
        #expect(!(await working.value))
        #expect(hosted.service.shareCalls.isEmpty)
        // The turn is given back.
        #expect(await hosted.hosted.perform(hosted.request(.setShare, shared: false)))
    }

    @Test("a Share the hosting service's own read does not show is reported failed (FR-187)")
    func shareIsReadBack() async throws {
        let hosted = try await liveApp(ended: Locked<Set<UUID>>([]))
        #expect(await hosted.hosted.perform(hosted.request(.setShare, shared: true)))
        // Make private is answered, and the app is still shared.
        hosted.service.dropShares()
        #expect(await hosted.hosted.handle(hosted.request(.setShare, shared: false))?.outcome == .failed)
        #expect(hosted.service.app(task: hosted.task)?.shared == true)
        hosted.service.dropShares(false)
        // Nor is it reported made when the app cannot be read afterwards.
        hosted.service.refuseAppReads(status: 503, code: "unavailable")
        #expect(await hosted.hosted.handle(hosted.request(.setShare, shared: false))?.outcome == .failed)
    }

    @Test("a start refused on_hold gives the request back: nothing pushed, stopped or reported failed")
    func startOnHold() async throws {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        hosted.rig.api.script {
            $0.startDeploy = { _, _, key in
                .refused(Refusal(code: .onHold, ruleID: nil, reason: nil), key: key.value, command: .startAction)
            }
        }
        #expect(!(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest))))
        #expect(hosted.rig.calls(.startDeploy).count == 1, "never sent again")
        #expect(hosted.rig.calls(.stopDeploy).isEmpty && hosted.rig.calls(.reportDeployFailed).isEmpty)
        #expect(!hosted.dockerArguments().contains { $0.first == "push" })
    }

    @Test("every report names its request: snapshot failed, build unavailable, stop and deploy failed")
    func reportsNameTheirRequest() async throws {
        let snapshot = try HostedRig()
        try FileManager.default.removeItem(at: snapshot.work)
        let snapshotRequest = snapshot.request(.snapshotWork)
        _ = await snapshot.hosted.perform(snapshotRequest)
        #expect(snapshot.body(.reportSnapshotFailed, as: ReportSnapshotFailedRequest.self)?.helperRequestID
            == snapshotRequest.id)

        let build = try HostedRig()
        try build.scenario(#"{"engine": "down"}"#)
        let buildRequest = build.request(.buildImage, snapshotHash: String(repeating: "e", count: 64))
        _ = await build.hosted.perform(buildRequest)
        #expect(build.body(.reportBuildUnavailable, as: ReportBuildUnavailableRequest.self)?.helperRequestID
            == buildRequest.id)

        let deploy = try HostedRig()
        let (_, digest) = try await deploy.snapshotAndBuild()
        deploy.service.refuseGrants(status: 403, code: "app_limit_reached")
        let stopped = deploy.request(.deployApp, digest: digest)
        _ = await deploy.hosted.perform(stopped)
        #expect(deploy.body(.stopDeploy, as: StopDeployRequest.self)?.helperRequestID == stopped.id)

        let failing = try HostedRig()
        let (_, failingDigest) = try await failing.snapshotAndBuild()
        try failing.scenario(#"{"push": "fail"}"#)
        let failed = failing.request(.deployApp, digest: failingDigest)
        _ = await failing.hosted.perform(failed)
        #expect(failing.body(.reportDeployFailed, as: ReportDeployFailedRequest.self)?.helperRequestID == failed.id)
    }

    @Test("snapshot, build and deploy report their steps and no result; Share and Remove app answer a result")
    func progressNotResults() async throws {
        let hosted = try HostedRig()
        let snapshot = hosted.request(.snapshotWork)
        #expect(await hosted.hosted.handle(snapshot) == nil)
        #expect(hosted.steps(of: snapshot.id).first == .snapshot)
        let hash = try #require(hosted.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash)
        let build = hosted.request(.buildImage, snapshotHash: hash)
        #expect(await hosted.hosted.handle(build) == nil)
        #expect(Set(hosted.steps(of: build.id)) == [.build])
        let digest = try #require(hosted.body(.recordImageDigest, as: RecordImageDigestRequest.self)?.imageDigest)
        let deploy = hosted.request(.deployApp, digest: digest)
        #expect(await hosted.hosted.handle(deploy) == nil)
        var order: [HostedRequestProgress.Step] = []
        for step in hosted.steps(of: deploy.id) where order.last != step { order.append(step) }
        #expect(order == [.upload, .startDatabase, .healthCheck])
        #expect(await hosted.hosted.handle(hosted.request(.setShare, shared: true))?.outcome == .finished)
    }

    @Test("a work reference is an absolute path or one under ~/; anything else is no folder")
    func workReferenceForms() {
        func folder(_ reference: String?) -> String? {
            HostedApps.workFolder(
                helperRequest(.snapshotWork, params: HelperRequestParams(workReference: reference)), home: "/Users/made-up"
            )?.path
        }
        #expect(folder("/tmp/work") == "/tmp/work")
        #expect(folder("~/Projects/app") == "/Users/made-up/Projects/app")
        #expect(folder("https://example.com/repo") == nil)
        #expect(folder("relative/path") == nil)
        #expect(folder(nil) == nil)
    }

    @Test("a snapshot request that names no work folder fails as not a folder")
    func noWorkReference() async throws {
        let hosted = try HostedRig()
        let request = helperRequest(.snapshotWork, params: HelperRequestParams(taskID: hosted.task, actionID: hosted.action))
        #expect(!(await hosted.hosted.perform(request)))
        #expect(hosted.body(.reportSnapshotFailed, as: ReportSnapshotFailedRequest.self)?.cause == .workReferenceNotAFolder)
    }

    @Test("a long step reports its step every heartbeat while it runs")
    func heartbeat() async throws {
        let hosted = try HostedRig()
        let request = hosted.request(.buildImage)
        // The step lasts until three reports came (one at once, two beats),
        // or the patience runs out.
        let beaten = try await hosted.hosted.withHeartbeat(request, .build) {
            await eventually { hosted.steps(of: request.id).count >= 3 }
        }
        #expect(beaten)
        #expect(Set(hosted.steps(of: request.id)) == [.build])
    }

    @Test("each hosting service deploy step maps to the card's step")
    func stepMapping() {
        let table: [(HostedDeploy.Step?, HostedRequestProgress.Step)] = [
            (nil, .upload), (.image, .upload), (.database, .startDatabase), (.function, .startDatabase),
            (.migrate, .healthCheck), (.healthCheck, .healthCheck), (.switch, .healthCheck),
            (.cleanup, .healthCheck), (.receipt, .healthCheck),
        ]
        for (step, expected) in table { #expect(HostedApps.progressStep(of: step) == expected) }
    }
}

@Suite("Hosted apps end to end through the helper")
struct HostedEndToEndTests {
    @Test("the helper's loop takes a task from snapshot to a recorded receipt, with stand-in Docker and hosting")
    func endToEnd() async throws {
        let hosted = try HostedRig()
        let runtime = HelperRuntime(
            api: hosted.rig.api, settings: hosted.rig.settings, timings: fastTimings, log: quietLog,
            hosting: .some(hosted.service.client()), hostedTimings: fastHosted)
        let queue = RequestQueue()
        let rig = hosted
        hosted.rig.api.script {
            $0.next = { _ in
                try await Task.sleep(for: .milliseconds(20))
                return HelperNext(request: queue.next(rig))
            }
        }
        let loop = Task { await runtime.run() }
        defer { loop.cancel() }
        let done = await eventually(within: 60) { !hosted.rig.calls(.recordDeployReceipt).isEmpty }
        #expect(done)
        await runtime.shutdown()
        _ = await loop.value
        // The three answer through their own commands, never a result.
        #expect(hosted.rig.calls(.reportRequestResult).isEmpty)
        #expect(!hosted.rig.calls(.reportRequestProgress).isEmpty)
        let commands = hosted.rig.api.calls.map(\.operation).filter {
            [.recordWorkSnapshot, .recordImageDigest, .startDeploy, .recordDeployReceipt].contains($0)
        }
        #expect(commands == [.recordWorkSnapshot, .recordImageDigest, .startDeploy, .recordDeployReceipt])
    }
}

/// Hands the end-to-end test's loop each request once the last one's
/// command is recorded, as the server would.
final class RequestQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var handed = 0

    func next(_ hosted: HostedRig) -> HelperRequest? {
        lock.withLock {
            switch handed {
            case 0:
                handed = 1
                return hosted.request(.snapshotWork)
            case 1:
                guard let hash = hosted.body(.recordWorkSnapshot, as: RecordWorkSnapshotRequest.self)?.snapshotHash
                else { return nil }
                handed = 2
                return hosted.request(.buildImage, snapshotHash: hash)
            case 2:
                guard let digest = hosted.body(.recordImageDigest, as: RecordImageDigestRequest.self)?.imageDigest
                else { return nil }
                handed = 3
                return hosted.request(.deployApp, digest: digest)
            default:
                return nil
            }
        }
    }
}
