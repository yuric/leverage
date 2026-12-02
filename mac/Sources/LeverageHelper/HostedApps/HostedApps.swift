import Foundation
import LeverageKit

/// How long the Hosted apps requests wait, and how often they look. Tests
/// shorten them.
struct HostedTimings: Sendable {
    /// `docker info`, `tag`, `login` and `logout`.
    var dockerCheck: Duration = .seconds(30)
    /// One image build.
    var buildLimit: Duration = .seconds(1800)
    /// One push.
    var pushLimit: Duration = .seconds(900)
    /// Between two reads of a running deploy or removal (hosting-api.md).
    var lookEvery: Duration = .seconds(2)
    /// The longest a deploy or a removal is followed before it counts as
    /// the hosting service not answering.
    var followAtMost: Duration = .seconds(900)
    /// Sends of one control API call the hosting service answered 429 or
    /// 5xx, or the network failed, the first included.
    var hostingAttempts: Int = 5
    /// The first pause between them, doubled up to 2 seconds (CL-31).
    var hostingPause: Duration = .milliseconds(500)
    /// How often a long step tells the server it is still going.
    var heartbeatEvery: Duration = .seconds(30)

    static let standard = HostedTimings()
}

/// Where the helper finds the Mac's hosted session (FR-188): read when a
/// call needs it, never kept.
protocol HostedSessionSource: Sendable {
    func current() -> String?
}

/// No hosted session: a build without one, or a helper not given its
/// Keychain item.
struct NoHostedSession: HostedSessionSource {
    func current() -> String? { nil }
}

/// The helper's part of Hosted apps (FR-173 to FR-180, FR-187): the
/// requests `snapshot_work`, `build_image`, `deploy_app`, `set_share` and
/// `remove_app`. Each reports through its own commands and then answers the
/// request's result; a refused or lost command is logged and the request
/// fails, and the server's 120-second timer takes it from there.
struct HostedApps: Sendable {
    /// Told while a long step runs, every `heartbeatEvery`; the contract
    /// has no channel for it yet, so the runtime passes a no-op.
    typealias Heartbeat = @Sendable (HelperRequest) async -> Void

    let api: any HelperAPI
    let hosting: (any HostingAPI)?
    let settings: HelperSettings
    let timings: HostedTimings
    let log: Log
    let heartbeat: Heartbeat

    init(
        api: any HelperAPI, hosting: (any HostingAPI)?, settings: HelperSettings,
        timings: HostedTimings = .standard, log: Log, heartbeat: @escaping Heartbeat = { _ in }
    ) {
        self.api = api
        self.hosting = hosting
        self.settings = settings
        self.timings = timings
        self.log = log
        self.heartbeat = heartbeat
    }

    var snapshots: WorkSnapshot { WorkSnapshot(supportFolder: settings.supportFolder) }

    var docker: DockerTool {
        DockerTool(program: DockerTool.locate(settings: settings), home: settings.home, timings: timings)
    }

    func handle(_ request: HelperRequest) async -> HelperRequestResult {
        let finished: Bool
        switch request.kind {
        case .snapshotWork: finished = await snapshot(request)
        case .buildImage: finished = await build(request)
        case .deployApp: finished = await deploy(request)
        case .setShare: finished = await setShare(request)
        case .removeApp: finished = await removeApp(request)
        default: finished = false
        }
        return HelperRequestResult(outcome: finished ? .finished : .failed, checks: [], toolVersion: nil)
    }

    // MARK: - snapshot_work (FR-172, FR-173)

    /// The work folder of a task. The helper request names no work
    /// reference, so this is the per-task work folder the runner makes for
    /// a task with none, as every Imaginarium task has (FR-172).
    func workFolder(taskID: UUID) -> URL {
        settings.workRoot.appendingPathComponent(taskID.contractString, isDirectory: true)
    }

    func snapshot(_ request: HelperRequest) async -> Bool {
        guard let taskID = request.params.taskID else {
            log.warning("snapshot request \(request.id.contractString) names no task")
            return false
        }
        let taken: (hash: String, path: URL)
        do {
            taken = try await withHeartbeat(request) {
                try snapshots.take(work: workFolder(taskID: taskID), taskID: taskID)
            }
        } catch let failure as WorkSnapshot.Failure {
            let cause: SnapshotFailureCause = failure == .notAFolder ? .workReferenceNotAFolder : .copyFailed
            log.warning("the work snapshot of task \(taskID.contractString) failed: \(cause.rawValue)")
            await send("report_snapshot_failed") { key in
                try await api.reportSnapshotFailed(taskID: taskID, ReportSnapshotFailedRequest(cause: cause), key: key)
            }
            return false
        } catch {
            return false
        }
        log.info("work snapshot of task \(taskID.contractString) taken")
        return await send("record_work_snapshot") { key in
            try await api.recordWorkSnapshot(
                taskID: taskID,
                RecordWorkSnapshotRequest(
                    helperRequestID: request.id, snapshotHash: taken.hash, snapshotPath: taken.path.path),
                key: key)
        }
    }

    // MARK: - build_image (FR-174, FR-175)

    /// Where the build keeps the manifest it built with, by image digest,
    /// for the deploy's push grant.
    func builtManifest(taskID: UUID, digest: String) -> URL {
        settings.supportFolder.appendingPathComponent("hosted", isDirectory: true)
            .appendingPathComponent(taskID.contractString, isDirectory: true)
            .appendingPathComponent("\(digest).manifest.json")
    }

    func build(_ request: HelperRequest) async -> Bool {
        guard let actionID = request.params.actionID, let taskID = request.params.taskID,
              let recorded = request.params.snapshotHash else {
            log.warning("build request \(request.id.contractString) lacks its action, task or snapshot hash")
            return false
        }
        let docker = docker
        if let cause = await docker.unavailable() {
            log.warning("the image of task \(taskID.contractString) cannot be built: \(cause.rawValue)")
            await send("report_build_unavailable") { key in
                try await api.reportBuildUnavailable(
                    actionID: actionID, ReportBuildUnavailableRequest(cause: cause), key: key)
            }
            return false
        }
        let snapshot = snapshots.location(taskID: taskID, hash: recorded)
        let manifest: HostedManifest
        do {
            manifest = try AppManifest.read(snapshot: snapshot)
        } catch {
            // A missing snapshot is a changed one; a snapshot without a
            // good manifest is the manifest's fault.
            let cause: DeployStopCause = WorkSnapshot.isFolder(snapshot) ? .manifestInvalid : .snapshotChanged
            return await stop(actionID, cause)
        }
        // The re-hash that binds the image to the reviewed bytes (FR-174).
        let current = try? await withHeartbeat(request) { try WorkSnapshot.hash(snapshot) }
        guard current == recorded else {
            log.warning("the snapshot of task \(taskID.contractString) changed since Submit; nothing is built")
            return await stop(actionID, .snapshotChanged)
        }
        let digest: String
        do {
            let scratch = settings.supportFolder.appendingPathComponent("hosted", isDirectory: true)
                .appendingPathComponent("build-\(request.id.contractString)", isDirectory: true)
            digest = try await withHeartbeat(request) {
                try await docker.build(
                    snapshot: snapshot, dockerfile: AppManifest.dockerfile(for: manifest), taskID: taskID,
                    scratch: scratch)
            }
        } catch {
            log.warning("the image of task \(taskID.contractString) did not build")
            return await stop(actionID, .buildFailed)
        }
        keep(manifest, at: builtManifest(taskID: taskID, digest: digest))
        log.info("image of task \(taskID.contractString) built")
        return await send("record_image_digest") { key in
            try await api.recordImageDigest(
                actionID: actionID,
                RecordImageDigestRequest(helperRequestID: request.id, imageDigest: digest, snapshotHash: recorded),
                key: key)
        }
    }

    private func keep(_ manifest: HostedManifest, at url: URL) {
        let manager = FileManager.default
        try? manager.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        if let data = try? JSONEncoder().encode(manifest) { try? data.write(to: url) }
    }

    // MARK: - deploy_app (FR-177 to FR-180)

    func deploy(_ request: HelperRequest) async -> Bool {
        let params = request.params
        guard let actionID = params.actionID, let taskID = params.taskID, let workspaceID = params.workspaceID,
              let digest = params.imageDigest else {
            log.warning("deploy request \(request.id.contractString) lacks its action, task, workspace or digest")
            return false
        }
        // Before Start action every failure stops the action (FR-180).
        guard let data = FileManager.default.contents(atPath: builtManifest(taskID: taskID, digest: digest).path),
              let manifest = try? JSONDecoder().decode(HostedManifest.self, from: data) else {
            log.warning("no manifest was kept for the approved image of task \(taskID.contractString)")
            return await stop(actionID, .manifestInvalid)
        }
        guard let hosting else { return await stop(actionID, .pushGrantRefused) }
        let grant: PushGrant
        do {
            grant = try await callHosting {
                try await hosting.requestPushGrant(PushGrantRequest(
                    workspaceID: workspaceID, taskID: taskID, actionID: actionID, imageDigest: digest,
                    catalogEntry: params.catalogEntry, manifest: manifest))
            }
        } catch {
            log.warning("no push grant for task \(taskID.contractString): \(Self.describe(error))")
            return await stop(actionID, .pushGrantRefused)
        }
        guard grant.imageDigest == digest else { return await stop(actionID, .pushGrantRefused) }

        let started = await send("start_deploy") { key in
            try await api.startDeploy(
                actionID: actionID, StartDeployRequest(helperRequestID: request.id, grantID: grant.grantID), key: key)
        }
        guard started else { return false }

        // After Start action every failure is Report deploy failed (FR-180).
        do {
            let pushed = try await withHeartbeat(request) {
                try await docker.push(taskID: taskID, digest: digest, grant: grant)
            }
            guard pushed == digest else {
                log.warning("the registry reported another digest for task \(taskID.contractString)")
                return await failed(actionID, .pushFailed)
            }
        } catch {
            log.warning("the image of task \(taskID.contractString) was not pushed")
            return await failed(actionID, .pushFailed)
        }

        var deploy: HostedDeploy
        do {
            deploy = try await callHosting { try await hosting.startDeploy(grantID: grant.grantID, imageDigest: digest) }
        } catch HostingError.refused(_, let code) {
            return await deployRefused(actionID, code: code)
        } catch {
            return await failed(actionID, .hostingUnreachable)
        }
        let deadline = ContinuousClock.now + timings.followAtMost
        var lastHeartbeat = ContinuousClock.now
        while deploy.state == .queued || deploy.state == .running {
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                return Task.isCancelled ? false : await failed(actionID, .hostingUnreachable)
            }
            try? await Task.sleep(for: timings.lookEvery)
            if ContinuousClock.now - lastHeartbeat >= timings.heartbeatEvery {
                await heartbeat(request)
                lastHeartbeat = ContinuousClock.now
            }
            do {
                deploy = try await callHosting { [deploy] in try await hosting.readDeploy(deploy.deployID) }
            } catch HostingError.refused(_, let code) {
                return await deployRefused(actionID, code: code)
            } catch {
                continue
            }
        }
        if deploy.state == .failed {
            let code = deploy.failure?.code ?? "internal"
            log.warning("the deploy of task \(taskID.contractString) failed: \(code)")
            guard let cause = HostedDeploy.failureCause(forCode: code) else { return false }
            return await failed(actionID, cause)
        }
        guard let receipt = deploy.receipt else { return await failed(actionID, .receiptInvalid) }
        log.info("task \(taskID.contractString) is live")
        // The receipt goes to the server as the hosting service wrote it;
        // the server checks it (FR-178).
        return await send("record_deploy_receipt") { key in
            try await api.recordDeployReceipt(actionID: actionID, RecordDeployReceiptRequest(receipt: receipt), key: key)
        }
    }

    /// A deploy call the hosting service refused for good.
    private func deployRefused(_ actionID: UUID, code: String) async -> Bool {
        switch code {
        case "grant_superseded": return false
        case "image_not_found", "digest_mismatch": return await failed(actionID, .pushFailed)
        default: return await failed(actionID, .hostingUnreachable)
        }
    }

    private func stop(_ actionID: UUID, _ cause: DeployStopCause) async -> Bool {
        await send("stop_deploy") { key in
            try await api.stopDeploy(actionID: actionID, StopDeployRequest(cause: cause), key: key)
        }
        return false
    }

    private func failed(_ actionID: UUID, _ cause: DeployFailureCause) async -> Bool {
        await send("report_deploy_failed") { key in
            try await api.reportDeployFailed(actionID: actionID, ReportDeployFailedRequest(cause: cause), key: key)
        }
        return false
    }

    // MARK: - set_share and remove_app (FR-180, FR-187)

    func setShare(_ request: HelperRequest) async -> Bool {
        let params = request.params
        guard let hosting, let actionID = params.actionID, let taskID = params.taskID,
              let workspaceID = params.workspaceID, let shared = params.shared else { return false }
        do {
            _ = try await callHosting {
                try await hosting.setShare(workspaceID: workspaceID, taskID: taskID, actionID: actionID, shared: shared)
            }
            return true
        } catch {
            log.warning("Share was not changed for task \(taskID.contractString): \(Self.describe(error))")
            return false
        }
    }

    /// The grant whose deploy alone a removal takes down, for the waive of
    /// a started deploy (FR-180); nil takes the whole app (FR-187). The
    /// request does not name one yet, so every removal is the whole app's.
    static func removalGrant(of request: HelperRequest) -> String? { nil }

    func removeApp(_ request: HelperRequest) async -> Bool {
        let params = request.params
        guard let hosting, let actionID = params.actionID, let taskID = params.taskID,
              let workspaceID = params.workspaceID else { return false }
        let grantID = Self.removalGrant(of: request)
        let deadline = ContinuousClock.now + timings.followAtMost
        while !Task.isCancelled, ContinuousClock.now < deadline {
            do {
                let removal = try await callHosting {
                    try await hosting.removeApp(
                        workspaceID: workspaceID, taskID: taskID, actionID: actionID, grantID: grantID)
                }
                if removal.removal.state == .done { return true }
            } catch let error as HostingError where !error.isWorthRetrying {
                log.warning("the app of task \(taskID.contractString) was not removed: \(Self.describe(error))")
                return false
            } catch {}
            await heartbeat(request)
            try? await Task.sleep(for: timings.lookEvery)
        }
        return false
    }

    // MARK: - Calls

    /// One control API call, sent again with backoff while the hosting
    /// service answers 429 or 5xx or the network fails (hosting-api.md).
    func callHosting<Answer: Sendable>(_ call: @Sendable () async throws -> Answer) async throws -> Answer {
        var pause = timings.hostingPause
        for attempt in 1...max(1, timings.hostingAttempts) {
            do {
                return try await call()
            } catch let error as HostingError where error.isWorthRetrying && attempt < timings.hostingAttempts {
                try? await Task.sleep(for: pause)
                pause = min(pause * 2, .seconds(2))
            }
        }
        throw HostingError.unreachable
    }

    /// Sends one of the helper's commands under one key, again with the
    /// same key while the network or the server fails, as the request
    /// loop sends a result. True when the server completed it.
    @discardableResult
    func send(_ name: String, _ command: @Sendable (IdempotencyKey) async throws -> PlainOutcome) async -> Bool {
        let key = IdempotencyKey()
        var pause = Duration.milliseconds(200)
        for attempt in 1...RequestLoop.reportAttempts {
            do {
                let outcome = try await command(key)
                if outcome.outcome == .completed { return true }
                if outcome.outcome == .refused {
                    log.warning("\(name) was refused: \(outcome.refusal?.code.rawValue ?? "")")
                    return false
                }
                // Pending: asked again under the same key until it ends.
            } catch {
                if !RequestLoop.isWorthSendingAgain(error) || Task.isCancelled
                    || attempt == RequestLoop.reportAttempts {
                    log.warning("\(name) could not be sent")
                    return false
                }
            }
            try? await Task.sleep(for: pause)
            pause = min(pause * 2, .seconds(2))
        }
        return false
    }

    /// Runs `work`, telling `heartbeat` every `heartbeatEvery` while it runs.
    func withHeartbeat<Value: Sendable>(
        _ request: HelperRequest, _ work: @Sendable () async throws -> Value
    ) async throws -> Value {
        let beat = Task { [heartbeat, timings] in
            while !Task.isCancelled {
                try? await Task.sleep(for: timings.heartbeatEvery)
                if Task.isCancelled { break }
                await heartbeat(request)
            }
        }
        defer { beat.cancel() }
        return try await work()
    }

    static func describe(_ error: any Error) -> String {
        guard let hosting = error as? HostingError else { return "an error" }
        switch hosting {
        case .notSignedIn: return "no hosted session"
        case .notConfigured: return "no hosting service configured"
        case .unreachable: return "the hosting service did not answer"
        case .refused(let status, let code): return "\(status) \(code)"
        }
    }
}
