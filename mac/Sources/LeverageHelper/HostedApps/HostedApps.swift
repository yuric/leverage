import Foundation
import LeverageKit

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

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

/// Where the helper finds the Mac's hosted session (FR-188): asked when a
/// call needs it.
protocol HostedSessionSource: Sendable {
    func current() -> String?
}

/// The helper's part of Hosted apps (FR-173 to FR-180, FR-187): the
/// requests `snapshot_work`, `build_image`, `deploy_app`, `set_share` and
/// `remove_app`. Each reports its step at least every 30 seconds while the
/// helper works on it, so the server's 120-second timer measures silence.
/// The first three are answered by their own commands, each naming the
/// request; the server refuses a result for them, so none is sent. A
/// refused or lost command is logged, and the timer takes it from there.
/// Share and Remove app answer a result as the other requests do: the
/// server writes app.share_set or app.removed only from a finished one,
/// and a failed one opens Live app change failed (FR-187).
struct HostedApps: Sendable {
    let api: any HelperAPI
    let hosting: (any HostingAPI)?
    let settings: HelperSettings
    let timings: HostedTimings
    let log: Log
    let snapshotLimits: WorkSnapshot.Limits
    /// Shared by every copy of this value, as the helper keeps one.
    let tasks = HostedTasks()

    init(
        api: any HelperAPI, hosting: (any HostingAPI)?, settings: HelperSettings,
        timings: HostedTimings = .standard, log: Log, snapshotLimits: WorkSnapshot.Limits = .standard
    ) {
        self.api = api
        self.hosting = hosting
        self.settings = settings
        self.timings = timings
        self.log = log
        self.snapshotLimits = snapshotLimits
    }

    /// Whether the request is answered by its own commands, not a result.
    static func answersItself(_ kind: HelperRequestKind) -> Bool {
        [.snapshotWork, .buildImage, .deployApp].contains(kind)
    }

    var snapshots: WorkSnapshot { WorkSnapshot(supportFolder: settings.supportFolder, limits: snapshotLimits) }

    var docker: DockerTool {
        DockerTool(program: DockerTool.locate(settings: settings), home: settings.home, timings: timings)
    }

    /// Does the request; nil for the three that answer themselves.
    func handle(_ request: HelperRequest) async -> HelperRequestResult? {
        let finished = await perform(request)
        if Self.answersItself(request.kind) { return nil }
        return HelperRequestResult(outcome: finished ? .finished : .failed, checks: [], toolVersion: nil)
    }

    /// Does the request; true when it reached its end (the snapshot, the
    /// digest or the receipt recorded; Share set; the app removed).
    func perform(_ request: HelperRequest) async -> Bool {
        await cleanUpLeftovers()
        switch request.kind {
        case .snapshotWork: return await snapshot(request)
        case .buildImage: return await build(request)
        case .deployApp: return await deploy(request)
        case .setShare: return await setShare(request)
        case .removeApp: return await removeApp(request)
        default: return false
        }
    }

    // MARK: - snapshot_work (FR-172, FR-173)

    /// The task's local work folder, as the request names it (FR-172): an
    /// absolute path or one under `~/`; nil for anything else.
    static func workFolder(_ request: HelperRequest, home: String) -> URL? {
        guard let reference = request.params.workReference?.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return nil }
        if reference.hasPrefix("/") { return URL(fileURLWithPath: reference, isDirectory: true) }
        if reference.hasPrefix("~/") {
            return URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent(String(reference.dropFirst(2)), isDirectory: true)
        }
        return nil
    }

    /// Opens `work` when it is one of the task's own folders, the only ones
    /// a deploy is built from (FR-172): `~/Leverage/Imaginarium/<task id>`,
    /// which Send to Ready makes and names as the work reference, or
    /// `<work root>/<task id>`, which a builder makes for a task with no
    /// reference. The work reference is text a builder submits, so any
    /// other folder, the home folder among them, is refused like a folder
    /// that does not exist. The folders above it may be links; the task's
    /// folder itself may not. It is opened once, and the snapshot reads it
    /// through that descriptor alone (`WorkSnapshot.OpenFolder`).
    static func openTaskFolder(_ work: URL, taskID: UUID, home: String, workRoot: URL) -> WorkSnapshot.OpenFolder? {
        let resolved = work.standardizedFileURL.resolvingSymlinksInPath().path
        let parents = [
            URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent("Leverage", isDirectory: true)
                .appendingPathComponent("Imaginarium", isDirectory: true),
            workRoot,
        ]
        for parent in parents {
            let above = parent.resolvingSymlinksInPath()
            guard above.appendingPathComponent(taskID.contractString, isDirectory: true).path == resolved else {
                continue
            }
            return WorkSnapshot.OpenFolder.open(named: taskID.contractString, in: above)
        }
        return nil
    }

    func snapshot(_ request: HelperRequest) async -> Bool {
        guard let taskID = request.params.taskID else {
            log.warning("snapshot request \(request.id.contractString) names no task")
            return false
        }
        // One snapshot of a task at a time, from its copy to the removal of
        // the others, so an older request never removes what a newer one
        // had recorded.
        try? await withHeartbeat(request, .snapshot) { await tasks.begin(taskID) }
        let recorded = await takeSnapshot(request, taskID: taskID)
        await tasks.end(taskID)
        return recorded
    }

    private func takeSnapshot(_ request: HelperRequest, taskID: UUID) async -> Bool {
        let taken: (hash: String, path: URL)
        do {
            taken = try await withHeartbeat(request, .snapshot) {
                guard let work = Self.workFolder(request, home: settings.home),
                      let folder = Self.openTaskFolder(
                          work, taskID: taskID, home: settings.home, workRoot: settings.workRoot)
                else { throw WorkSnapshot.Failure.notAFolder }
                return try snapshots.take(folder: folder, taskID: taskID)
            }
        } catch let failure as WorkSnapshot.Failure {
            // A folder past the caps is a copy that failed: the owner sees
            // that reason and Try again (FR-173).
            let cause: SnapshotFailureCause = failure == .notAFolder ? .workReferenceNotAFolder : .copyFailed
            let detail = failure == .tooLarge ? " (over the snapshot's caps)" : ""
            log.warning("the work snapshot of task \(taskID.contractString) failed: \(cause.rawValue)\(detail)")
            await send("report_snapshot_failed") { key in
                try await api.reportSnapshotFailed(
                    taskID: taskID, ReportSnapshotFailedRequest(helperRequestID: request.id, cause: cause), key: key)
            }
            return false
        } catch {
            return false
        }
        log.info("work snapshot of task \(taskID.contractString) taken")
        let recorded = await send("record_work_snapshot") { key in
            try await api.recordWorkSnapshot(
                taskID: taskID,
                RecordWorkSnapshotRequest(
                    helperRequestID: request.id, snapshotHash: taken.hash, snapshotPath: taken.path.path),
                key: key)
        }
        // The task keeps the snapshot the server recorded, and only that.
        if recorded { snapshots.keepOnly(taskID: taskID, hash: taken.hash) }
        return recorded
    }

    // MARK: - build_image (FR-174, FR-175)

    /// `<support folder>/hosted`: the build's scratch folders and each
    /// push's Docker configuration folder, each removed when it ends.
    var hostedFolder: URL { settings.supportFolder.appendingPathComponent("hosted", isDirectory: true) }

    func build(_ request: HelperRequest) async -> Bool {
        guard let actionID = request.params.actionID, let taskID = request.params.taskID,
              let recorded = request.params.snapshotHash else {
            log.warning("build request \(request.id.contractString) lacks its action, task or snapshot hash")
            return false
        }
        await progress(request, .build)
        let docker = docker
        if let cause = await docker.unavailable() {
            log.warning("the image of task \(taskID.contractString) cannot be built: \(cause.rawValue)")
            await send("report_build_unavailable") { key in
                try await api.reportBuildUnavailable(
                    actionID: actionID, ReportBuildUnavailableRequest(helperRequestID: request.id, cause: cause),
                    key: key)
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
            return await stop(request, actionID, cause)
        }
        // The re-hash that binds the image to the reviewed bytes (FR-174).
        let current = try? await withHeartbeat(request, .build) { try WorkSnapshot.hash(snapshot) }
        guard current == recorded else {
            log.warning("the snapshot of task \(taskID.contractString) changed since Submit; nothing is built")
            return await stop(request, actionID, .snapshotChanged)
        }
        let digest: String
        do {
            let scratch = hostedFolder.appendingPathComponent("build-\(request.id.contractString)", isDirectory: true)
            digest = try await withHeartbeat(request, .build) {
                try await docker.build(
                    snapshot: snapshot, dockerfile: AppManifest.dockerfile(for: manifest),
                    dockerignore: AppManifest.dockerignore(for: manifest), taskID: taskID, scratch: scratch)
            }
        } catch {
            log.warning("the image of task \(taskID.contractString) did not build")
            return await stop(request, actionID, .buildFailed)
        }
        log.info("image of task \(taskID.contractString) built")
        return await send("record_image_digest") { key in
            try await api.recordImageDigest(
                actionID: actionID,
                RecordImageDigestRequest(helperRequestID: request.id, imageDigest: digest, snapshotHash: recorded),
                key: key)
        }
    }

    // MARK: - deploy_app (FR-177 to FR-180)

    /// The manifest of the approved snapshot, read again from it at deploy
    /// time once its hash is still the one the request names; nothing the
    /// build left behind is read. A snapshot whose hash changed is
    /// `snapshot_changed`; a missing hash or a manifest that is missing or
    /// fails `AppManifest.read`'s checks is `manifest_invalid`.
    func approvedManifest(_ request: HelperRequest, taskID: UUID) -> ApprovedManifest {
        guard let hash = request.params.snapshotHash else { return .refused(.manifestInvalid) }
        let snapshot = snapshots.location(taskID: taskID, hash: hash)
        guard WorkSnapshot.isFolder(snapshot), (try? WorkSnapshot.hash(snapshot)) == hash else {
            return .refused(.snapshotChanged)
        }
        guard let manifest = try? AppManifest.read(snapshot: snapshot) else { return .refused(.manifestInvalid) }
        return .read(manifest)
    }

    enum ApprovedManifest: Equatable {
        case read(HostedManifest)
        case refused(DeployStopCause)
    }

    func deploy(_ request: HelperRequest) async -> Bool {
        let params = request.params
        guard let actionID = params.actionID, let taskID = params.taskID, let workspaceID = params.workspaceID,
              let digest = params.imageDigest else {
            log.warning("deploy request \(request.id.contractString) lacks its action, task, workspace or digest")
            return false
        }
        // The push grant reserves the app's place: it and Start action take
        // the task's turn, so a removal never runs between them.
        try? await withHeartbeat(request, .upload) { await tasks.begin(taskID) }
        let granted = await grantAndStart(request, actionID: actionID, taskID: taskID, workspaceID: workspaceID,
                                          digest: digest)
        await tasks.end(taskID)
        guard let hosting, let grant = granted else { return false }

        // After Start action every failure is Report deploy failed (FR-180).
        do {
            let pushed = try await withHeartbeat(request, .upload) {
                try await docker.push(taskID: taskID, digest: digest, grant: grant, configParent: hostedFolder)
            }
            guard pushed == digest else {
                log.warning("the registry reported another digest for task \(taskID.contractString)")
                return await failed(request, actionID, .pushFailed)
            }
        } catch {
            log.warning("the image of task \(taskID.contractString) was not pushed")
            return await failed(request, actionID, .pushFailed)
        }

        var deploy: HostedDeploy
        do {
            deploy = try await callHosting { try await hosting.startDeploy(grantID: grant.grantID, imageDigest: digest) }
        } catch HostingError.refused(_, let code) {
            return await deployRefused(request, actionID, code: code)
        } catch {
            return await failed(request, actionID, .hostingUnreachable)
        }
        let deadline = ContinuousClock.now + timings.followAtMost
        var reported = Self.progressStep(of: deploy.step)
        await progress(request, reported)
        var lastReport = ContinuousClock.now
        while deploy.state == .queued || deploy.state == .running {
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                return Task.isCancelled ? false : await failed(request, actionID, .hostingUnreachable)
            }
            try? await Task.sleep(for: timings.lookEvery)
            let step = Self.progressStep(of: deploy.step)
            if step != reported || ContinuousClock.now - lastReport >= timings.heartbeatEvery {
                await progress(request, step)
                reported = step
                lastReport = ContinuousClock.now
            }
            do {
                deploy = try await callHosting { [deploy] in try await hosting.readDeploy(deploy.deployID) }
            } catch HostingError.refused(_, let code) {
                return await deployRefused(request, actionID, code: code)
            } catch {
                continue
            }
        }
        if deploy.state == .failed {
            let code = deploy.failure?.code ?? "internal"
            log.warning("the deploy of task \(taskID.contractString) failed: \(code)")
            guard let cause = HostedDeploy.failureCause(forCode: code) else { return false }
            return await failed(request, actionID, cause)
        }
        guard let text = deploy.receiptJSON, let receipt = try? RecordDeployReceiptRequest(receiptJSON: text) else {
            return await failed(request, actionID, .receiptInvalid)
        }
        log.info("task \(taskID.contractString) is live")
        // The receipt goes to the server byte for byte as the hosting
        // service wrote it; the server checks it (FR-178).
        return await send("record_deploy_receipt") { key in
            try await api.recordDeployReceipt(actionID: actionID, receipt, key: key)
        }
    }

    /// Before Start action every failure stops the action (FR-180): the
    /// approved manifest, the push grant and Start action, the heartbeat
    /// covering the first two. The started grant, or nil.
    private func grantAndStart(
        _ request: HelperRequest, actionID: UUID, taskID: UUID, workspaceID: UUID, digest: String
    ) async -> PushGrant? {
        let params = request.params
        if await tasks.wasRemoved(action: actionID) {
            log.warning("the app of task \(taskID.contractString) was removed; no push grant is asked")
            return nil
        }
        let manifest: HostedManifest
        let approved = (try? await withHeartbeat(request, .upload) { approvedManifest(request, taskID: taskID) })
            ?? .refused(.manifestInvalid)
        switch approved {
        case .read(let read): manifest = read
        case .refused(let cause):
            log.warning("the approved snapshot of task \(taskID.contractString) gives no manifest: \(cause.rawValue)")
            _ = await stop(request, actionID, cause)
            return nil
        }
        guard let hosting else {
            _ = await stop(request, actionID, .pushGrantRefused)
            return nil
        }
        let grant: PushGrant
        do {
            grant = try await withHeartbeat(request, .upload) {
                try await callHosting {
                    try await hosting.requestPushGrant(PushGrantRequest(
                        workspaceID: workspaceID, taskID: taskID, actionID: actionID, imageDigest: digest,
                        catalogEntry: params.catalogEntry, manifest: manifest))
                }
            }
        } catch {
            log.warning("no push grant for task \(taskID.contractString): \(Self.describe(error))")
            _ = await stop(request, actionID, .pushGrantRefused)
            return nil
        }
        guard grant.imageDigest == digest else {
            _ = await stop(request, actionID, .pushGrantRefused)
            return nil
        }
        let started = await send("start_deploy") { key in
            try await api.startDeploy(
                actionID: actionID, StartDeployRequest(helperRequestID: request.id, grantID: grant.grantID), key: key)
        }
        // A start refused (on_hold among others) gives the request back;
        // the server queues another deploy_app once the hold closes.
        return started ? grant : nil
    }

    /// The Live app card's step of a hosting service deploy step
    /// (hosting-api.md's table).
    static func progressStep(of step: HostedDeploy.Step?) -> HostedRequestProgress.Step {
        switch step {
        case nil, .image: return .upload
        case .database, .function: return .startDatabase
        case .migrate, .healthCheck, .switch, .cleanup, .receipt: return .healthCheck
        }
    }

    /// A deploy call the hosting service refused for good.
    private func deployRefused(_ request: HelperRequest, _ actionID: UUID, code: String) async -> Bool {
        switch code {
        case "grant_superseded": return false
        case "image_not_found", "digest_mismatch": return await failed(request, actionID, .pushFailed)
        default: return await failed(request, actionID, .hostingUnreachable)
        }
    }

    private func stop(_ request: HelperRequest, _ actionID: UUID, _ cause: DeployStopCause) async -> Bool {
        await send("stop_deploy") { key in
            try await api.stopDeploy(
                actionID: actionID, StopDeployRequest(helperRequestID: request.id, cause: cause), key: key)
        }
        return false
    }

    private func failed(_ request: HelperRequest, _ actionID: UUID, _ cause: DeployFailureCause) async -> Bool {
        await send("report_deploy_failed") { key in
            try await api.reportDeployFailed(
                actionID: actionID, ReportDeployFailedRequest(helperRequestID: request.id, cause: cause), key: key)
        }
        return false
    }

    // MARK: - set_share and remove_app (FR-180, FR-187)

    func setShare(_ request: HelperRequest) async -> Bool {
        let params = request.params
        guard let hosting, let actionID = params.actionID, let taskID = params.taskID,
              let workspaceID = params.workspaceID, let shared = params.shared else { return false }
        do {
            _ = try await withHeartbeat(request, .share) {
                try await callHosting {
                    try await hosting.setShare(
                        workspaceID: workspaceID, taskID: taskID, actionID: actionID, shared: shared)
                }
            }
            return true
        } catch {
            log.warning("Share was not changed for task \(taskID.contractString): \(Self.describe(error))")
            return false
        }
    }

    /// The grant whose deploy alone a removal takes down (scope deploy): for
    /// the waive or cancel of a started deploy (FR-180), or Remove app after
    /// a deploy whose receipt failed its check (FR-178). Nil takes the whole
    /// app (scope app, FR-187).
    static func removalGrant(of request: HelperRequest) -> String? {
        request.params.scope == .deploy ? request.params.grantID : nil
    }

    func removeApp(_ request: HelperRequest) async -> Bool {
        let params = request.params
        guard let hosting, let actionID = params.actionID, let taskID = params.taskID,
              let workspaceID = params.workspaceID else { return false }
        if request.params.scope == .deploy, request.params.grantID == nil {
            log.warning("remove request \(request.id.contractString) has scope deploy but names no grant")
            return false
        }
        let grantID = Self.removalGrant(of: request)
        let outcome = (try? await withHeartbeat(request, .remove) {
            await tasks.begin(taskID)
            let outcome = await followRemoval(
                hosting, workspaceID: workspaceID, taskID: taskID, actionID: actionID, grantID: grantID)
            // Only an app that is gone takes the task's snapshots and images
            // with it: a deploy removed while an earlier version stays live
            // leaves them (FR-187).
            if case .done(let left) = outcome, left == nil || left == .removed {
                await tasks.appRemoved(action: actionID)
                await cleanUp(taskID: taskID)
            }
            await tasks.end(taskID)
            return outcome
        }) ?? .failed
        return outcome != .failed
    }

    /// How a removal ended: failed, or done, with the state the app was
    /// left in (nil when the hosting service has no app of the task).
    enum RemovalOutcome: Equatable {
        case failed
        case done(HostedApp.State?)
    }

    /// Asks for the removal every look until the hosting service reports it
    /// done. `404 not_found` for the whole app names no app of the task:
    /// nothing is there to take down, which counts as done, as for the place
    /// a push grant held for a deploy that never started (FR-180). For one
    /// grant it may also name a grant the service no longer keeps, so the
    /// app is read: none, or one removed, is done; one never live (reserved)
    /// is what that grant's deploy made, so the whole app goes; one live may
    /// be that deploy's, and is never reported removed.
    private func followRemoval(
        _ hosting: any HostingAPI, workspaceID: UUID, taskID: UUID, actionID: UUID, grantID: String?
    ) async -> RemovalOutcome {
        let deadline = ContinuousClock.now + timings.followAtMost
        var grantID = grantID
        while !Task.isCancelled, ContinuousClock.now < deadline {
            do {
                let removal = try await callHosting { [grantID] in
                    try await hosting.removeApp(
                        workspaceID: workspaceID, taskID: taskID, actionID: actionID, grantID: grantID)
                }
                if removal.removal.state == .done { return .done(removal.app.state) }
            } catch HostingError.refused(404, "not_found") {
                guard grantID != nil else {
                    log.info("the hosting service has no app of task \(taskID.contractString) to remove")
                    return .done(nil)
                }
                switch await readAppState(hosting, workspaceID: workspaceID, taskID: taskID) {
                case .none:
                    return .done(nil)
                case .some(.some(.removed)):
                    return .done(.removed)
                case .some(.some(.reserved)), .some(.some(.removing)):
                    grantID = nil
                case .some(.some(.live)):
                    log.warning("the hosting service no longer knows the grant of task \(taskID.contractString)'s "
                        + "deploy, and its app is live: it is not reported removed")
                    return .failed
                case .some(.none):
                    break
                }
            } catch let error as HostingError where !error.isWorthRetrying {
                log.warning("the app of task \(taskID.contractString) was not removed: \(Self.describe(error))")
                return .failed
            } catch {}
            try? await Task.sleep(for: timings.lookEvery)
        }
        return .failed
    }

    /// The task's app as the hosting service reads it: nil when it has
    /// none, `.some(nil)` when the read failed.
    private func readAppState(_ hosting: any HostingAPI, workspaceID: UUID, taskID: UUID) async
        -> HostedApp.State?? {
        do {
            return .some(try await callHosting { try await hosting.readApp(workspaceID: workspaceID, taskID: taskID) }
                .state)
        } catch HostingError.refused(404, _) {
            return nil
        } catch {
            return .some(nil)
        }
    }

    /// `<support folder>/hosted/clean-up`: a file per task whose clean-up
    /// is not done yet, kept until it is.
    var cleanUpFolder: URL { hostedFolder.appendingPathComponent("clean-up", isDirectory: true) }

    /// Once the task's app is gone nothing of it is deployed again (the
    /// hosting service keeps a removed app's binding to its task), so its
    /// snapshots and local images go too. A clean-up that fails, Docker
    /// stopped among other causes, is kept on disk and done again at the
    /// helper's next hosted request (`cleanUpLeftovers`).
    func cleanUp(taskID: UUID) async {
        let manager = FileManager.default
        let pending = cleanUpFolder.appendingPathComponent(taskID.contractString)
        try? manager.createDirectory(
            at: cleanUpFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = manager.createFile(atPath: pending.path, contents: Data())
        let snapshotsGone = snapshots.removeAll(taskID: taskID)
        let imagesGone = await docker.removeImages(taskID: taskID)
        if snapshotsGone && imagesGone {
            try? manager.removeItem(at: pending)
        } else {
            log.warning("the clean-up of task \(taskID.contractString) is not done; it is tried again later")
        }
    }

    /// Does again every clean-up `cleanUp` could not finish, each in its
    /// task's turn.
    func cleanUpLeftovers() async {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: cleanUpFolder.path)) ?? []
        for taskID in names.compactMap(UUID.init(uuidString:)) {
            await tasks.begin(taskID)
            await cleanUp(taskID: taskID)
            await tasks.end(taskID)
        }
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

    /// Reports the step a hosted request is on, under a key of its own; a
    /// failed report is logged and the work goes on.
    func progress(_ request: HelperRequest, _ step: HostedRequestProgress.Step) async {
        guard !Task.isCancelled else { return }
        do {
            _ = try await api.reportHostedProgress(
                requestID: request.id, HostedRequestProgress(step: step), key: IdempotencyKey())
        } catch {
            log.warning("could not report the \(step.rawValue) step of request \(request.id.contractString)")
        }
    }

    /// Runs `work`, reporting `step` now and every `heartbeatEvery` while
    /// it runs, so the server's 120 seconds measure silence, not the work.
    func withHeartbeat<Value: Sendable>(
        _ request: HelperRequest, _ step: HostedRequestProgress.Step, _ work: @Sendable () async throws -> Value
    ) async throws -> Value {
        await progress(request, step)
        let beat = Task { [self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: timings.heartbeatEvery)
                if Task.isCancelled { break }
                await progress(request, step)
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
