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
    /// the hosting service not answering: the hosting service's 15 minutes
    /// after which no deploy step up to the switch begins, and 2 minutes
    /// for a switch already begun and its receipt (hosting-api.md, "The
    /// deploy object"). A deploy still running then can no longer go live.
    /// It is also past the 15 minutes after which a call starts again a
    /// removal whose worker stopped ("Remove a task's app").
    var followAtMost: Duration = .seconds(1020)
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
/// requests `snapshot_work`, `build_image`, `deploy_app`, `set_share`,
/// `remove_app`, `rename_app` and `read_app_name`. Each but the last
/// reports its step at least every 30 seconds while the helper works on
/// it, so the server's 120-second timer measures silence.
/// The first three are answered by their own commands, each naming the
/// request; the server refuses a result for them, so none is sent. A
/// refused or lost command is logged, and the timer takes it from there.
/// Share, Remove app, Rename app and Read app name answer a result as the
/// other requests do: the server writes app.share_set, app.removed or
/// app.renamed only from a finished one, and a failed change opens Live
/// app change failed (FR-187, FR-205). A rename reports its step and has
/// it accepted before each call to the hosting service, and a finished
/// rename or read answers the app's `app_name` and `app_address`. Reading
/// the name changes nothing: it reports no step, takes no turn of the
/// task and asks nobody whether it is still wanted.
struct HostedApps: Sendable {
    let api: any HelperAPI
    let hosting: (any HostingAPI)?
    let settings: HelperSettings
    let timings: HostedTimings
    let log: Log
    let snapshotLimits: WorkSnapshot.Limits
    /// Shared by every copy of this value, as the helper keeps one.
    let tasks = HostedTasks()
    /// What each pending clean-up owns, kept here too in case its note on
    /// disk could not be written or read.
    let cleanUpLists = CleanUpLists()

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

    var imageTool: any HostedImageTool {
        #if LEVERAGE_PUBLIC_RELEASE
        // The public build never falls back to Docker: HelperConfiguration
        // always names the bundled tools' folder, and without the builder
        // and pusher there (or any folder, the empty `/var/empty`) the build
        // reports bundled_image_tools_unavailable.
        return ManagedImageTool(
            tools: settings.managedImageToolsFolder ?? URL(fileURLWithPath: "/var/empty", isDirectory: true),
            supportFolder: settings.supportFolder, timings: timings)
        #else
        #if LEVERAGE_MANAGED_IMAGE_REHEARSAL
        if let tools = settings.managedImageToolsFolder {
            return ManagedImageTool(tools: tools, supportFolder: settings.supportFolder, timings: timings)
        }
        #endif
        return DockerTool(program: DockerTool.locate(settings: settings), home: settings.home, timings: timings)
        #endif
    }

    /// Does the request; nil for the three that answer themselves.
    func handle(_ request: HelperRequest) async -> HelperRequestResult? {
        let done = await performReporting(request)
        if Self.answersItself(request.kind) { return nil }
        let named = done.finished ? done.app : nil
        return HelperRequestResult(
            outcome: done.finished ? .finished : .failed, checks: [], toolVersion: nil,
            appFound: done.removal.flatMap(Self.appFound), appLeft: done.removal.flatMap(Self.appLeft),
            appName: named?.name, appAddress: named?.address, renameNotMade: done.renameNotMade ? true : nil)
    }

    /// Does the request; true when it reached its end (the snapshot, the
    /// digest or the receipt recorded; Share set; the app removed).
    func perform(_ request: HelperRequest) async -> Bool {
        await performReporting(request).finished
    }

    /// Whether a removal found an app of the task on the hosting service,
    /// the only evidence the server takes that the hosting service binds
    /// the task's app to an action (FR-180): nil when it failed.
    static func appFound(_ outcome: RemovalOutcome) -> Bool? {
        guard case .done(let left) = outcome else { return nil }
        return left != nil
    }

    /// The state a finished removal left the task's app in, as the server
    /// takes it (`app_left`): nil when it failed, when the hosting service
    /// has no app of the task, and for a state a finished removal cannot
    /// leave.
    static func appLeft(_ outcome: RemovalOutcome) -> String? {
        guard case .done(let left?) = outcome else { return nil }
        switch left {
        case .reserved, .live, .removed: return left.rawValue
        case .removing: return nil
        }
    }

    /// `perform`, with how a removal ended (nil for any other kind), and
    /// whether a failed rename is known not to have been made.
    private func performReporting(
        _ request: HelperRequest
    ) async -> (finished: Bool, removal: RemovalOutcome?, app: HostedApp?, renameNotMade: Bool) {
        // Clean-ups left from earlier requests come first, while this one
        // already reports its first step, so they never make it silent. A
        // read of the app's name reports no step (the server refuses one),
        // so it leaves them to the next request.
        if request.kind != .readAppName, await hasLeftovers() {
            try? await withHeartbeat(request, Self.firstStep(of: request.kind)) { await cleanUpLeftovers() }
        }
        switch request.kind {
        case .snapshotWork: return (await snapshot(request), nil, nil, false)
        case .buildImage: return (await build(request), nil, nil, false)
        case .deployApp: return (await deploy(request), nil, nil, false)
        case .setShare: return (await setShare(request), nil, nil, false)
        case .removeApp:
            let outcome = await removal(request)
            return (outcome != .failed, outcome, nil, false)
        case .renameApp:
            switch await rename(request) {
            case .renamed(let app): return (true, nil, app, false)
            case .notMade: return (false, nil, nil, true)
            case .unknown: return (false, nil, nil, false)
            }
        case .readAppName:
            let app = await readName(request)
            return (app != nil, nil, app, false)
        default: return (false, nil, nil, false)
        }
    }

    /// The step a hosted request reports first.
    static func firstStep(of kind: HelperRequestKind) -> HostedRequestProgress.Step {
        switch kind {
        case .snapshotWork: .snapshot
        case .buildImage: .build
        case .setShare: .share
        case .removeApp: .remove
        case .renameApp: .rename
        default: .upload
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
    /// that does not exist. The two parents are opened first, and `work`
    /// is the task's folder only when it is the same folder as the one
    /// named by the task id in a parent opened then. The folders above it
    /// may be links; the task's folder itself may not. The snapshot reads
    /// it through the descriptor answered (`WorkSnapshot.OpenFolder`).
    static func openTaskFolder(_ work: URL, taskID: UUID, home: String, workRoot: URL) -> WorkSnapshot.OpenFolder? {
        let parents = [
            URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent("Leverage", isDirectory: true)
                .appendingPathComponent("Imaginarium", isDirectory: true),
            workRoot,
        ].compactMap(WorkSnapshot.OpenFolder.open)
        return openTaskFolder(work, taskID: taskID, parents: parents)
    }

    /// `work` opened, when it is the folder named by the task id in one of
    /// the `parents`, opened before.
    static func openTaskFolder(
        _ work: URL, taskID: UUID, parents: [WorkSnapshot.OpenFolder]
    ) -> WorkSnapshot.OpenFolder? {
        guard let named = WorkSnapshot.OpenFolder.openNotLink(work) else { return nil }
        for parent in parents {
            guard let child = parent.child(taskID.contractString), child.isSame(as: named) else { continue }
            return child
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
        let taken: (hash: String, path: URL, fresh: Bool)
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
        // A clean-up still pending from an app removed earlier no longer
        // owns a snapshot of this name: this request made it, or found it.
        // That is on disk before the server hears of the snapshot.
        guard spare(taskID: taskID, snapshots: [taken.hash]) else {
            log.warning("the snapshot of task \(taskID.contractString) could not be kept from a pending clean-up")
            if taken.fresh { _ = snapshots.remove(names: [taken.hash], taskID: taskID) }
            await send("report_snapshot_failed") { key in
                try await api.reportSnapshotFailed(
                    taskID: taskID, ReportSnapshotFailedRequest(helperRequestID: request.id, cause: .copyFailed),
                    key: key)
            }
            return false
        }
        log.info("work snapshot of task \(taskID.contractString) taken")
        let sent = await sendCommand("record_work_snapshot") { key in
            try await api.recordWorkSnapshot(
                taskID: taskID,
                RecordWorkSnapshotRequest(
                    helperRequestID: request.id, snapshotHash: taken.hash, snapshotPath: taken.path.path),
                key: key)
        }
        switch sent {
        case .completed:
            // The task keeps the snapshot the server recorded, and only that.
            snapshots.keepOnly(taskID: taskID, hash: taken.hash)
        case .refused where taken.fresh:
            // Refused for good, and made by this request: it is no snapshot
            // the server recorded. One the take found already there may be.
            _ = snapshots.remove(names: [taken.hash], taskID: taskID)
        case .refused, .unsent:
            // Not answered: the server may have recorded it, so it stays.
            break
        }
        return sent == .completed
    }

    // MARK: - build_image (FR-174, FR-175)

    /// `<support folder>/hosted`: temporary folders for builds and pushes
    /// and local storage for the private image backend.
    var hostedFolder: URL { settings.supportFolder.appendingPathComponent("hosted", isDirectory: true) }

    /// The prefixes of the folders a build or a push makes in `hosted/` and
    /// removes when it ends. A push's folder holds the grant's registry
    /// credential while it runs.
    static let scratchPrefixes = ["build-", "crane-config-", "docker-config-"]

    /// Removes the build and push folders a helper that crashed or was
    /// killed left in `hosted/`, so that no registry credential outlives its
    /// push. Called at start, before the first request is taken; retained
    /// images and pending clean-ups are kept. Nothing is followed through a
    /// link. Answers how many entries were removed.
    @discardableResult
    func removeLeftoverScratch() -> Int {
        guard let support = WorkSnapshot.OpenFolder.openNotLink(settings.supportFolder),
              let hosted = support.child("hosted"), let names = hosted.names() else { return 0 }
        let leftovers = names.filter { name in Self.scratchPrefixes.contains { name.hasPrefix($0) } }
        for name in leftovers { hosted.removeEntry(name) }
        return leftovers.count
    }

    func build(_ request: HelperRequest) async -> Bool {
        guard let actionID = request.params.actionID, let taskID = request.params.taskID,
              let recorded = request.params.snapshotHash else {
            log.warning("build request \(request.id.contractString) lacks its action, task or snapshot hash")
            return false
        }
        await progress(request, .build)
        let tool = imageTool
        if let cause = await tool.unavailable() {
            log.warning("the image of task \(taskID.contractString) cannot be built: \(cause.rawValue)")
            await send("report_build_unavailable") { key in
                try await api.reportBuildUnavailable(
                    actionID: actionID, ReportBuildUnavailableRequest(helperRequestID: request.id, cause: cause),
                    key: key)
            }
            return false
        }
        // The image is made in the task's turn, so a removal's clean-up
        // never runs while the image is being built and retained.
        try? await withHeartbeat(request, .build) { await tasks.begin(taskID) }
        let built = await buildInTurn(request, actionID: actionID, taskID: taskID, recorded: recorded, tool: tool)
        await tasks.end(taskID)
        return built
    }

    private func buildInTurn(
        _ request: HelperRequest, actionID: UUID, taskID: UUID, recorded: String, tool: any HostedImageTool
    ) async -> Bool {
        if await tasks.wasRemoved(action: actionID) {
            log.warning("the app of task \(taskID.contractString) was removed; no image is built")
            return false
        }
        // A missing snapshot, or one reached through a link, is a changed
        // one; a snapshot without a good manifest is the manifest's fault.
        guard let snapshot = snapshots.realLocation(taskID: taskID, hash: recorded) else {
            return await stop(request, actionID, .snapshotChanged)
        }
        guard let manifest = try? AppManifest.read(snapshot: snapshot) else {
            return await stop(request, actionID, .manifestInvalid)
        }
        // The re-hash that binds the image to the reviewed bytes (FR-174).
        let current = try? await withHeartbeat(request, .build) {
            snapshots.currentHash(taskID: taskID, hash: recorded)
        }
        guard current == recorded else {
            log.warning("the snapshot of task \(taskID.contractString) changed since Submit; nothing is built")
            return await stop(request, actionID, .snapshotChanged)
        }
        let digest: String
        do {
            let scratch = hostedFolder.appendingPathComponent("build-\(request.id.contractString)", isDirectory: true)
            digest = try await withHeartbeat(request, .build) {
                try await tool.build(
                    snapshot: snapshot, dockerfile: AppManifest.dockerfile(for: manifest),
                    dockerignore: AppManifest.dockerignore(for: manifest), taskID: taskID, scratch: scratch)
            }
        } catch {
            log.warning("the image of task \(taskID.contractString) did not build")
            return await stop(request, actionID, .buildFailed)
        }
        // Nor the tags this build made, the same as an earlier build's
        // when the work is unchanged.
        guard spare(taskID: taskID, images: [
            DockerTool.localTag(taskID: taskID, digest: digest), DockerTool.buildingTag(taskID: taskID),
        ]) else {
            log.warning("the image of task \(taskID.contractString) could not be kept from a pending clean-up")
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
        guard let snapshot = snapshots.realLocation(taskID: taskID, hash: hash),
              snapshots.currentHash(taskID: taskID, hash: hash) == hash else {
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
        let tool = imageTool
        let granted = await grantAndStart(request, actionID: actionID, taskID: taskID, workspaceID: workspaceID,
                                          digest: digest, tool: tool)
        await tasks.end(taskID)
        guard let hosting, let grant = granted else { return false }

        // After Start action every failure is Report deploy failed (FR-180).
        // The push reads the retained layout, which a rebuild of the task may
        // replace: it takes the task's turn, so the two never overlap.
        try? await withHeartbeat(request, .upload) { await tasks.begin(taskID) }
        let pushing: Result<String, any Error>
        do {
            pushing = .success(try await withHeartbeat(request, .upload) {
                try await tool.push(taskID: taskID, digest: digest, grant: grant, configParent: hostedFolder)
            })
        } catch {
            pushing = .failure(error)
        }
        await tasks.end(taskID)
        do {
            let pushed = try pushing.get()
            guard pushed == digest else {
                log.warning("the registry reported another digest for task \(taskID.contractString)")
                return await failed(request, actionID, .pushFailed)
            }
        } catch HostedImageError.approvedImageUnavailable {
            return await failed(request, actionID, .approvedImageUnavailable)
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
        _ request: HelperRequest, actionID: UUID, taskID: UUID, workspaceID: UUID, digest: String,
        tool: any HostedImageTool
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
        // Only an unchanged snapshot's image is checked (FR-180).
        do {
            try await withHeartbeat(request, .upload) { try tool.verifyApprovedImage(taskID: taskID, digest: digest) }
        } catch HostedImageError.approvedImageUnavailable {
            _ = await failed(request, actionID, .approvedImageUnavailable)
            return nil
        } catch {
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

    /// Sets Share, in the task's turn. The hosting service takes a Share
    /// from any request, in whatever order they arrive, so an older one
    /// must never be sent after a newer: the last thing before each call
    /// is the server's word that this request is still the one being made
    /// (it refuses the progress of one the timer ended, or a new helper
    /// token replaced), and the turn is held from that word to the call's
    /// end, so no other request of the task is worked in between. What the
    /// service then holds is read back, and a Share it does not show is
    /// reported failed: the card says the sharing is not confirmed.
    ///
    /// The request's change sequence goes with the call: the service
    /// changes nothing for a Share whose sequence is not greater than the
    /// last it applied, so one that reaches it after a newer one, however
    /// it got past the server's word, never lands (FR-187).
    func setShare(_ request: HelperRequest) async -> Bool {
        let params = request.params
        guard let hosting, let actionID = params.actionID, let taskID = params.taskID,
              let workspaceID = params.workspaceID, let shared = params.shared else { return false }
        await tasks.begin(taskID)
        let made: Bool
        do {
            made = try await withHeartbeat(request, .share) {
                _ = try await callHosting {
                    guard await stillWanted(request, .share) else { throw NoLongerWanted() }
                    return try await hosting.setShare(
                        workspaceID: workspaceID, taskID: taskID, actionID: actionID, shared: shared,
                        sequence: params.shareSequence)
                }
                let app = try await callHosting { try await hosting.readApp(workspaceID: workspaceID, taskID: taskID) }
                return app.shared == shared
            }
            if !made { log.warning("Share for task \(taskID.contractString) is not what was asked for after the change") }
        } catch is NoLongerWanted {
            log.warning("Share for task \(taskID.contractString) is no longer wanted; nothing was changed")
            made = false
        } catch {
            log.warning("Share was not changed for task \(taskID.contractString): \(Self.describe(error))")
            made = false
        }
        await tasks.end(taskID)
        return made
    }

    // MARK: - rename_app and read_app_name (FR-205)

    /// Renames the task's app, in the task's turn, as Share is set: the last
    /// thing before each call to the hosting service is the server's word
    /// that this request is still the one being made, and the turn is held
    /// to the call's end. The request's change sequence goes with the call,
    /// so one that reaches the service after a newer one never lands.
    ///
    /// How it ended: renamed, with the app the service answers; not made,
    /// when no call was sent or the first call sent was refused outright
    /// (`refusedOutright`: a 4xx other than 429); otherwise unknown, since
    /// a call sent with no answer, or with a 429 or any 5xx, 504 among them,
    /// may have renamed the app all the same, and neither a later refusal
    /// nor the server's word that the request is no longer wanted undoes
    /// that. The server may then name the owner as the renamer of a name
    /// read later (FR-205).
    func rename(_ request: HelperRequest) async -> RenameOutcome {
        let params = request.params
        guard let hosting, let actionID = params.actionID, let taskID = params.taskID,
              let workspaceID = params.workspaceID, let prefix = params.prefix,
              let sequence = params.renameSequence else {
            log.warning("a rename_app request names too little to be made")
            return .notMade
        }
        await tasks.begin(taskID)
        let calls = RenameCalls()
        let outcome: RenameOutcome
        do {
            outcome = .renamed(try await withHeartbeat(request, .rename) {
                try await callHosting {
                    guard await stillWanted(request, .rename) else { throw NoLongerWanted() }
                    let call = await calls.send()
                    do {
                        return try await hosting.renameApp(
                            workspaceID: workspaceID, taskID: taskID, actionID: actionID, prefix: prefix,
                            sequence: sequence)
                    } catch let error as HostingError where call == 1 && Self.refusedOutright(error) {
                        await calls.refuseFirst()
                        throw error
                    }
                }
            })
        } catch is NoLongerWanted {
            log.warning("the rename of task \(taskID.contractString) is no longer wanted; it is not asked for again")
            outcome = await calls.notMade ? .notMade : .unknown
        } catch {
            log.warning("the app of task \(taskID.contractString) was not renamed: \(Self.describe(error))")
            outcome = await calls.notMade ? .notMade : .unknown
        }
        await tasks.end(taskID)
        return outcome
    }

    /// Whether `error` proves that a rename call made no rename: the hosting
    /// service refused it with a 4xx other than 429, or the call was never
    /// sent, for want of a hosted session or a configured service. Any
    /// other answer, a 5xx the client does not send again (504) included,
    /// leaves the rename unknown.
    static func refusedOutright(_ error: HostingError) -> Bool {
        switch error {
        case .refused(let status, _): return (400..<500).contains(status) && status != 429
        case .notSignedIn, .notConfigured: return true
        case .unreachable: return false
        }
    }

    /// How a rename ended (`rename`).
    enum RenameOutcome: Sendable {
        case renamed(HostedApp)
        case notMade
        case unknown
    }

    /// The rename calls one request sent, and whether the first was refused
    /// for good.
    private actor RenameCalls {
        private var sent = 0
        private var firstRefused = false

        /// Counts a call about to be sent; its number, from 1.
        func send() -> Int {
            sent += 1
            return sent
        }

        func refuseFirst() { firstRefused = true }

        /// No call was sent, or the first was refused outright.
        var notMade: Bool { sent == 0 || firstRefused }
    }

    /// Reads the task's app, for its name and address: nil when the hosting
    /// service refuses or does not answer. It changes nothing, so it reports
    /// no step and takes no turn.
    func readName(_ request: HelperRequest) async -> HostedApp? {
        let params = request.params
        guard let hosting, let taskID = params.taskID, let workspaceID = params.workspaceID else {
            log.warning("a read_app_name request names too little to be made")
            return nil
        }
        do {
            return try await callHosting { try await hosting.readApp(workspaceID: workspaceID, taskID: taskID) }
        } catch {
            log.warning("the app of task \(taskID.contractString) could not be read: \(Self.describe(error))")
            return nil
        }
    }

    /// A request the server no longer counts as being made.
    struct NoLongerWanted: Error {}

    /// Whether the server, asked now, still takes the request's progress:
    /// only a completed report says so. A refusal, or no answer, does not.
    /// The completed report is the helper's acknowledgement of the request,
    /// by its id: the server counts a change as taken up from it, and from
    /// nothing earlier, so no Share or removal reaches the hosting service
    /// for a request the server does not know this helper has.
    func stillWanted(_ request: HelperRequest, _ step: HostedRequestProgress.Step) async -> Bool {
        guard !Task.isCancelled else { return false }
        let outcome = try? await api.reportHostedProgress(
            requestID: request.id, HostedRequestProgress(step: step), key: IdempotencyKey())
        return outcome?.outcome == .completed
    }

    /// The grant whose deploy alone a removal takes down (scope deploy): for
    /// the waive or cancel of a started deploy (FR-180), or Remove app after
    /// a deploy whose receipt failed its check (FR-178). Nil takes the whole
    /// app (scope app, FR-187).
    static func removalGrant(of request: HelperRequest) -> String? {
        request.params.scope == .deploy ? request.params.grantID : nil
    }

    /// Removes what the request names, and how that ended: `.failed` too
    /// for a request that names too little.
    func removal(_ request: HelperRequest) async -> RemovalOutcome {
        let params = request.params
        guard let hosting, let actionID = params.actionID, let taskID = params.taskID,
              let workspaceID = params.workspaceID else { return .failed }
        if request.params.scope == .deploy, request.params.grantID == nil {
            log.warning("remove request \(request.id.contractString) has scope deploy but names no grant")
            return .failed
        }
        let grantID = Self.removalGrant(of: request)
        let outcome = (try? await withHeartbeat(request, .remove) {
            await tasks.begin(taskID)
            let outcome = await followRemoval(
                hosting, request, workspaceID: workspaceID, taskID: taskID, actionID: actionID, grantID: grantID)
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
        return outcome
    }

    /// How a removal ended: failed, or done, with the state the app was
    /// left in (nil when the hosting service has no app of the task).
    enum RemovalOutcome: Equatable {
        case failed
        case done(HostedApp.State?)
    }

    /// Asks for the removal every look until the hosting service reports it
    /// done. As for a Share, the last thing before each call is the
    /// server's word that the request is still being made (`stillWanted`):
    /// that report, which names the request, is also what tells the server
    /// that this helper has taken the request up (FR-187).
    ///
    /// `404 not_found` names no app of the task: nothing is there to take
    /// down, which counts as done, as for the place a push grant held for a
    /// deploy that never started (FR-180). For one grant the hosting
    /// service answers `404 grant_not_found` when the task's app is there
    /// and the grant is none of its (hosting-api.md, Remove app), so the
    /// app is read, as it is after a `not_found` for a grant: none, or one
    /// removed, is done; one being removed is looked at again; one reserved
    /// or live is never reported removed and never taken whole in the
    /// grant's stead, and the grant is kept for the next try. Only those
    /// two documented codes are read so.
    private func followRemoval(
        _ hosting: any HostingAPI, _ request: HelperRequest, workspaceID: UUID, taskID: UUID, actionID: UUID,
        grantID: String?
    ) async -> RemovalOutcome {
        let deadline = ContinuousClock.now + timings.followAtMost
        while !Task.isCancelled, ContinuousClock.now < deadline {
            do {
                let removal = try await callHosting {
                    guard await stillWanted(request, .remove) else { throw NoLongerWanted() }
                    return try await hosting.removeApp(
                        workspaceID: workspaceID, taskID: taskID, actionID: actionID, grantID: grantID)
                }
                if removal.removal.state == .done { return .done(removal.app.state) }
            } catch HostingError.refused(404, let code) where code == "not_found" || code == "grant_not_found" {
                guard grantID != nil || code != "not_found" else {
                    log.info("the hosting service has no app of task \(taskID.contractString) to remove")
                    return .done(nil)
                }
                switch await readApp(hosting, workspaceID: workspaceID, taskID: taskID) {
                case .none:
                    return .done(nil)
                case .state(.removed):
                    return .done(.removed)
                case .state(.reserved), .state(.live):
                    // A reserved place may go live with a Retry deploy at any
                    // moment: the whole app is never taken in the grant's
                    // stead, and a live one is never reported removed.
                    log.warning("the hosting service no longer knows the grant of task \(taskID.contractString)'s "
                        + "deploy, and its app is still there: it is not reported removed")
                    return .failed
                case .refused:
                    return .failed
                case .state(.removing), .unanswered:
                    break
                }
            } catch is NoLongerWanted {
                log.warning("the removal of task \(taskID.contractString)'s app is no longer wanted; it is not asked for")
                return .failed
            } catch let error as HostingError where !error.isWorthRetrying {
                log.warning("the app of task \(taskID.contractString) was not removed: \(Self.describe(error))")
                return .failed
            } catch {}
            try? await Task.sleep(for: timings.lookEvery)
        }
        return .failed
    }

    /// What a read of the task's app answered.
    enum AppRead: Equatable {
        /// `404 not_found`, the documented answer for a task with no app.
        case none
        case state(HostedApp.State)
        /// Any other refusal: nothing is known of the app.
        case refused
        /// No answer, worth asking again.
        case unanswered
    }

    private func readApp(_ hosting: any HostingAPI, workspaceID: UUID, taskID: UUID) async -> AppRead {
        do {
            return .state(try await callHosting {
                try await hosting.readApp(workspaceID: workspaceID, taskID: taskID)
            }.state)
        } catch HostingError.refused(404, "not_found") {
            return .none
        } catch let error as HostingError where !error.isWorthRetrying {
            log.warning("the app of task \(taskID.contractString) could not be read: \(Self.describe(error))")
            return .refused
        } catch {
            return .unanswered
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
        await sendCommand(name, command) == .completed
    }

    /// How a command sent by `sendCommand` ended: completed, refused by the
    /// server, or never answered.
    enum Sent: Equatable {
        case completed, refused, unsent
    }

    /// `send`, telling a refusal from a command never answered.
    func sendCommand(_ name: String, _ command: @Sendable (IdempotencyKey) async throws -> PlainOutcome) async -> Sent {
        let key = IdempotencyKey()
        var pause = Duration.milliseconds(200)
        for attempt in 1...RequestLoop.reportAttempts {
            do {
                let outcome = try await command(key)
                if outcome.outcome == .completed { return .completed }
                if outcome.outcome == .refused {
                    log.warning("\(name) was refused: \(outcome.refusal?.code.rawValue ?? "")")
                    return .refused
                }
                // Pending: asked again under the same key until it ends.
            } catch {
                if !RequestLoop.isWorthSendingAgain(error) || RequestLoop.exhaustedWorkspaceLockRetry(error) || Task.isCancelled
                    || attempt == RequestLoop.reportAttempts {
                    log.warning("\(name) could not be sent")
                    return .unsent
                }
            }
            try? await Task.sleep(for: pause)
            pause = min(pause * 2, .seconds(2))
        }
        return .unsent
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
