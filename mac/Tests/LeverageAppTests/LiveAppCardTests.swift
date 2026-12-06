import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

private typealias Fixtures = LiveAppFixtures

/// The Live app card (FR-181, FR-187, HA-16): its state from the task page's
/// `live_app`, its words, and the command each button sends.
@MainActor
@Suite("Live app card")
struct LiveAppCardTests {
    private func card(_ page: TaskPage, app: HostedApp? = nil) -> LiveAppCard? {
        LiveAppCard.make(page: page, app: app)
    }

    private static let address = URL(string: Fixtures.address)!

    // MARK: the state

    @Test("no live_app, no card, even with a Deploy a live app in the contract")
    func noCard() {
        #expect(card(Fixtures.page(nil, action: Fixtures.action(.requested))) == nil)
        #expect(card(Fixtures.page(nil, action: nil)) == nil)
    }

    @Test("each step of live_app puts the card in its state")
    func states() {
        let cases: [(String, TaskPage, LiveAppState)] = [
            ("not started", Fixtures.notStarted, .waitingForReview),
            ("snapshot", Fixtures.snapshot, .waitingForReview),
            ("build", Fixtures.building, .working(step: .build, since: Fixtures.start, deployStarted: false)),
            ("waiting for approval", Fixtures.waitingForApproval, .waitingForApproval(digest: Fixtures.digest)),
            ("uploading", Fixtures.uploading,
             .working(step: .upload, since: Fixtures.start.addingTimeInterval(100), deployStarted: false)),
            ("deploying", Fixtures.deploying(nil),
             .working(step: .upload, since: Fixtures.start.addingTimeInterval(110), deployStarted: true)),
            ("live", Fixtures.live(), .live(LiveAppDetails(address: Self.address, shared: false, databaseFull: false))),
            ("shared", Fixtures.live(shared: true),
             .live(LiveAppDetails(address: Self.address, shared: true, databaseFull: false))),
            ("removed", Fixtures.removed, .noAppLeft(.removed)),
            ("waived", Fixtures.waived, .noAppLeft(.waived)),
            ("cancelled", Fixtures.cancelled, .noAppLeft(.cancelled)),
            ("unknown", Fixtures.unknown, .unknown),
        ]
        for (name, page, expected) in cases {
            #expect(card(page)?.state == expected, "\(name)")
        }
    }

    @Test("a failed step reads by the task's open hold, with the cause live_app names")
    func failedStates() {
        for cause in SnapshotFailureCause.allCases {
            #expect(card(Fixtures.snapshotFailed(cause))?.state == .snapshotFailed(cause))
        }
        for cause in BuildUnavailableCause.allCases {
            #expect(card(Fixtures.buildUnavailable(cause))?.state == .buildNotPossible(cause))
        }
        let after: [(DeployFailureCause, LiveAppStep)] = [
            (.approvedImageUnavailable, .upload), (.pushFailed, .upload), (.healthCheckFailed, .check),
            (.hostingUnreachable, .check), (.receiptInvalid, .check), (.noHelperRunning, .upload),
        ]
        #expect(after.map(\.0) == DeployFailureCause.allCases)
        for (cause, step) in after {
            #expect(card(Fixtures.deployFailed(cause))?.state == .failedAfterStart(step: step, cause: cause))
        }
        let before: [(DeployStopCause, LiveAppStep)] = [
            (.manifestInvalid, .build), (.buildFailed, .build), (.snapshotChanged, .build), (.pushGrantRefused, .upload),
        ]
        #expect(before.map(\.0) == DeployStopCause.allCases)
        for (cause, step) in before {
            #expect(card(Fixtures.stopped(cause))?.state == .failedBeforeStart(step: step, cause: cause))
        }
    }

    @Test("a failure with no cause, or one this version does not know, still shows its state")
    func causeMissing() {
        #expect(card(Fixtures.deployFailed(nil))?.state == .failedAfterStart(step: .check, cause: nil))
        #expect(card(Fixtures.buildUnavailable(nil))?.state == .buildNotPossible(nil))
        #expect(card(Fixtures.snapshotFailed(nil))?.state == .snapshotFailed(nil))
        #expect(card(Fixtures.stopped(nil))?.state == .failedBeforeStart(step: .build, cause: nil))
        let strange = Fixtures.page(
            Fixtures.liveApp(.failed, cause: "made_up_cause"), action: Fixtures.action(.stopped),
            holds: [Fixtures.hold(.actionStopped)])
        #expect(card(strange)?.state == .failedBeforeStart(step: .build, cause: nil))
        #expect(card(strange)?.headline == "Couldn't build it on this Mac.")
    }

    @Test("the card follows live_app, not the action's state or the events")
    func followsLiveApp() {
        // An action still approved while live_app already says deploying.
        let page = Fixtures.page(
            Fixtures.liveApp(.deploying, helperStep: .healthCheck), action: Fixtures.action(.approved))
        #expect(card(page)?.state == .working(step: .check, since: nil, deployStarted: true))
        // Share and removal come from live_app; the events are only for the log.
        let removedEvent = Fixtures.page(
            Fixtures.liveApp(.live, address: Fixtures.address, shared: true), action: Fixtures.action(.done),
            events: [Fixtures.event(.appRemoved, seq: 11, actorKind: .owner)])
        #expect(card(removedEvent)?.state == .live(LiveAppDetails(
            address: Self.address, shared: true, databaseFull: false)))
    }

    // MARK: the steps

    @Test("a deploy's current step comes from the helper's step")
    func stepDerivation() {
        #expect(LiveAppCard.step(helperStep: nil) == .upload)
        #expect(LiveAppCard.step(helperStep: .snapshot) == .upload)
        #expect(LiveAppCard.step(helperStep: .build) == .upload)
        #expect(LiveAppCard.step(helperStep: .upload) == .upload)
        #expect(LiveAppCard.step(helperStep: .startDatabase) == .database)
        #expect(LiveAppCard.step(helperStep: .healthCheck) == .check)
        let steps: [(HostedRequestProgress.Step?, LiveAppStep)] = [
            (nil, .upload), (.upload, .upload), (.startDatabase, .database), (.healthCheck, .check),
        ]
        for (helper, step) in steps {
            #expect(card(Fixtures.deploying(helper))?.state
                == .working(step: step, since: Fixtures.start.addingTimeInterval(110), deployStarted: true))
        }
    }

    @Test("the checklist names the four steps in order, with the current one in progress")
    func checklist() throws {
        let rows = try #require(card(Fixtures.uploading)?.steps)
        #expect(rows.map(\.name) == ["Build on this Mac", "Upload to Leverage", "Start the database", "Check it answers"])
        #expect(rows.map(\.progress) == [.done, .current, .notYet, .notYet])
        #expect(rows.map(\.accessibilityLabel) == [
            "Build on this Mac, done", "Upload to Leverage, in progress", "Start the database, not started yet",
            "Check it answers, not started yet",
        ])
        #expect(card(Fixtures.uploading)?.headline == "Uploading to Leverage…")
        #expect(card(Fixtures.building)?.headline == "Building on this Mac…")
        #expect(card(Fixtures.deploying(.startDatabase))?.headline == "Starting the database…")
        #expect(card(Fixtures.deploying(.healthCheck))?.headline == "Checking it answers…")
        #expect(card(Fixtures.live())?.steps.isEmpty == true)
    }

    @Test("elapsed time shows from 30 seconds on, in minutes and seconds")
    func elapsedWords() {
        #expect(LiveAppWords.elapsed(seconds: 0) == nil)
        #expect(LiveAppWords.elapsed(seconds: 29) == nil)
        #expect(LiveAppWords.elapsed(seconds: 30) == "30 s")
        #expect(LiveAppWords.elapsed(seconds: 59) == "59 s")
        #expect(LiveAppWords.elapsed(seconds: 60) == "1 min")
        #expect(LiveAppWords.elapsed(seconds: 80) == "1 min 20 s")
        #expect(LiveAppWords.elapsed(seconds: 3_900) == "1 h 5 min")
        #expect(LiveAppWords.elapsed(seconds: 3_600) == "1 h")
    }

    @Test("the card counts from the moment its current step began")
    func elapsedOnCard() throws {
        let building = try #require(card(Fixtures.building))
        #expect(building.elapsed(now: Fixtures.start.addingTimeInterval(29)) == nil)
        #expect(building.elapsed(now: Fixtures.start.addingTimeInterval(80)) == "1 min 20 s")
        let live = try #require(card(Fixtures.live()))
        #expect(live.elapsed(now: Fixtures.start.addingTimeInterval(800)) == nil)
    }

    // MARK: the words

    @Test("build not possible says what to start (HA-16)")
    func buildWords() {
        let words = BuildUnavailableCause.allCases.map { card(Fixtures.buildUnavailable($0))?.headline ?? "" }
        #expect(words == [
            "Open Docker to build this app.",
            "Install Docker Desktop, then open it, to build this app.",
            "Docker needs the containerd image store. Turn it on in Docker Desktop's settings.",
            "Open Leverage on this Mac to build this app.",
            "Reinstall Leverage on this Mac to restore its built-in image tools.",
        ])
        #expect(card(Fixtures.buildUnavailable(nil))?.headline == "This app can't be built on this Mac right now.")
    }

    @Test("a work snapshot that failed says why")
    func snapshotWords() {
        let words = SnapshotFailureCause.allCases.map { card(Fixtures.snapshotFailed($0))?.headline ?? "" }
        #expect(words == [
            "Couldn't copy the work for its review: Leverage wasn't running on this Mac.",
            "Couldn't copy the work for its review: where the work is isn't a folder on this Mac.",
            "Couldn't copy the work for its review: the folder couldn't be copied.",
        ])
    }

    @Test("a failure after the start names the step and the reason in plain words (HA-16)")
    func failureWords() {
        let words = DeployFailureCause.allCases.map { card(Fixtures.deployFailed($0))?.headline ?? "" }
        #if LEVERAGE_PUBLIC_RELEASE
        let unavailable = "Couldn't upload it to Leverage: the approved build is missing or damaged on this Mac, "
            + "or was made with Docker by an earlier Leverage."
        #else
        let unavailable = "Couldn't upload it to Leverage: the approved build is missing or damaged on this Mac."
        #endif
        #expect(words == [
            unavailable,
            "Couldn't upload it to Leverage: the upload didn't finish.",
            "Couldn't put it online: the app didn't answer its health check within 2 minutes.",
            "Couldn't put it online: Leverage's hosting couldn't be reached.",
            "Couldn't put it online: the confirmation from Leverage's hosting didn't check out.",
            "Couldn't upload it to Leverage: Leverage stopped on this Mac before it finished.",
        ])
    }

    @Test("a failure before the start names the step and the reason in plain words")
    func stopWords() {
        let words = DeployStopCause.allCases.map { card(Fixtures.stopped($0))?.headline ?? "" }
        #expect(words == [
            "Couldn't build it on this Mac: the app's manifest is missing or not valid.",
            "Couldn't build it on this Mac: the build stopped with an error.",
            "Couldn't build it on this Mac: the work changed after its review, so it wasn't built.",
            "Couldn't upload it to Leverage: Leverage's hosting turned the upload down.",
        ])
    }

    @Test("the other states say plainly where the app stands, and a full database says so (HA-12)")
    func stateWords() {
        #expect(card(Fixtures.live())?.headline == "Online. Only you can open it.")
        #expect(card(Fixtures.live(shared: true))?.headline == "Online. Anyone with the link can open it.")
        #expect(card(Fixtures.live(), app: Fixtures.app(databaseFull: true))?.headline == "The app's database is full.")
        #expect(card(Fixtures.removed)?.headline
            == "No app left. The app, its database and its images were taken down.")
        #expect(card(Fixtures.waived)?.headline == "No app left. Deploy a live app was waived.")
        #expect(card(Fixtures.cancelled)?.headline == "No app left. The task was cancelled.")
        #expect(card(Fixtures.unknown)?.headline == "This version of Leverage can't show where this app stands.")
        #expect(card(Fixtures.notStarted)?.headline
            == "It goes online after the work passes its review and you approve the deploy.")
        #expect(card(Fixtures.waitingForApproval)?.headline == "Built on this Mac. It goes online when you approve it.")
    }

    // MARK: the buttons

    @Test("each state offers the choices FR-181 gives it")
    func buttons() {
        let cases: [(String, TaskPage, [LiveAppButton])] = [
            ("not started", Fixtures.notStarted, []),
            ("snapshot", Fixtures.snapshot, []),
            ("snapshot failed", Fixtures.snapshotFailed(.copyFailed), [.tryAgain, .waive]),
            ("build not possible", Fixtures.buildUnavailable(.dockerNotRunning), [.tryAgain, .waive]),
            ("build", Fixtures.building, []),
            ("uploading", Fixtures.uploading, []),
            ("deploying", Fixtures.deploying(.startDatabase), [.waive]),
            ("waiting for approval", Fixtures.waitingForApproval, [.approveDeploy, .stop]),
            ("failed after start", Fixtures.deployFailed(.pushFailed), [.tryAgain, .waive]),
            ("failed after start, receipt failed", Fixtures.deployFailed(.receiptInvalid),
             [.tryAgain, .waive, .removeApp]),
            ("failed before start", Fixtures.stopped(.buildFailed), [.returnForRework, .waive]),
            ("failed before start, no rework", Fixtures.stopped(.buildFailed, rework: false), [.waive]),
            ("live", Fixtures.live(), [.open, .copyLink, .shareOn, .removeApp]),
            ("shared", Fixtures.live(shared: true), [.open, .copyLink, .shareOff, .removeApp]),
            // No address means no Open or Copy; Share and Remove app follow the server alone.
            ("live, no address", Fixtures.live(address: nil), [.shareOn, .removeApp]),
            ("waived, teardown failed", Fixtures.waivedTeardownFailed, [.removeApp]),
            ("cancelled, teardown failed", Fixtures.cancelledTeardownFailed, [.removeApp]),
            ("removed", Fixtures.removed, []),
            ("waived", Fixtures.waived, []),
            ("cancelled", Fixtures.cancelled, []),
            ("unknown", Fixtures.unknown, []),
        ]
        for (name, page, expected) in cases {
            #expect(card(page)?.buttons == expected, "\(name)")
        }
    }

    @Test("Share on, Share off and Remove app follow share_offered and remove_offered exactly, in every step (FR-181)")
    func offeredFlags() {
        let none = Fixtures.liveApp(.live, address: Fixtures.address)
        #expect(none.shareOffered == false && none.removeOffered == false)
        func page(_ step: LiveApp.Step, shared: Bool, share: Bool, remove: Bool, pending: LiveApp.Pending?) -> TaskPage {
            Fixtures.page(
                Fixtures.liveApp(
                    step, cause: step == .failed ? DeployFailureCause.healthCheckFailed.rawValue : nil,
                    address: Fixtures.address, shared: shared, pending: pending, shareOffered: share,
                    removeOffered: remove),
                holds: step == .failed ? [Fixtures.hold(.deployFailed)] : [])
        }
        let steps: [LiveApp.Step] = [
            .notStarted, .snapshot, .build, .waitingForApproval, .uploading, .deploying, .live, .failed, .removed,
            .waived, .cancelled, .unknown("later"),
        ]
        let pendings: [LiveApp.Pending?] = [nil] + LiveApp.Pending.allCases
        for step in steps {
            for shared in [false, true] {
                for pending in pendings {
                    for (share, remove) in [(false, false), (true, false), (false, true), (true, true)] {
                        let made = card(page(step, shared: shared, share: share, remove: remove, pending: pending))
                        let buttons = made?.buttons ?? []
                        let label = "\(step) shared \(shared) pending \(String(describing: pending)) \(share) \(remove)"
                        let sharing = buttons.filter { $0 == .shareOn || $0 == .shareOff }
                        #expect(sharing == (share ? [shared ? .shareOff : .shareOn] : []), "\(label)")
                        #expect(buttons.contains(.removeApp) == remove, "\(label)")
                    }
                }
            }
        }
    }

    @Test("a live app with a change pending offers Share and Remove app only if the server says so")
    func pendingFollowsServer() {
        let both = card(Fixtures.live(pending: .shareOn, shareOffered: true, removeOffered: true))
        #expect(both?.buttons == [.open, .copyLink, .shareOn, .removeApp])
        #expect(card(Fixtures.live(shared: true, shareOffered: false, removeOffered: true))?.buttons
            == [.open, .copyLink, .removeApp])
        #expect(card(Fixtures.live(shared: true, shareOffered: true, removeOffered: false))?.buttons
            == [.open, .copyLink, .shareOff])
    }

    @Test("A lost approved image sends the same task back for rework from its current card")
    func missingApprovedImage() async throws {
        let page = Fixtures.missingApprovedImage(removeOffered: true)
        let (model, owner, _, _, _) = await loaded(page)
        #expect(model.card?.buttons == [.returnForRework])
        #expect(model.card?.headline.contains("approved build is missing or damaged") == true)
        #expect(card(Fixtures.missingApprovedImage(offersRework: false))?.buttons == [])
        for button in [LiveAppButton.tryAgain, .waive, .removeApp] { await model.perform(button) }
        #expect(owner.calls.isEmpty)
        await model.perform(.returnForRework)
        let selection = try #require(model.rework?.selection)
        #expect(selection.criteria.map(\.id) == [Fixtures.criterionID])
        model.rework?.selection.selected = [Fixtures.criterionID]
        await model.confirmRework()
        let call = try #require(owner.calls.last)
        #expect(call.operation == .returnForRework)
        #expect(call.path == ["id": Fixtures.taskID.contractString])
        #expect(call.body?["criterion_ids"] == .array([.string(Fixtures.criterionID.contractString)]))
        #expect(call.body?["live_app_revision"] == .number(Double(Fixtures.revision)))
        #expect(call.body?["binding"]?["item_id"] == .string(page.inboxItems[0].id.contractString))
        #expect(call.body?["binding"]?["choice"] == .string("return_for_rework"))
    }

    @Test("Remove app is offered on a waived or cancelled app only when its teardown failed, and sends Remove app")
    func removeAfterTeardownFailed() async throws {
        for page in [Fixtures.waived, Fixtures.cancelled] {
            #expect(card(page)?.buttons == [])
        }
        for page in [Fixtures.waivedTeardownFailed, Fixtures.cancelledTeardownFailed] {
            let (model, owner, _, _, _) = await loaded(page)
            #expect(model.card?.buttons == [.removeApp])
            await model.perform(.removeApp)
            #expect(model.isConfirmingRemove)
            await model.confirmRemove()
            let call = try #require(owner.calls.last)
            #expect(call.operation == .removeApp)
            #expect(call.path == ["id": Fixtures.actionID.contractString])
        }
    }

    @Test("a button the server does not offer sends nothing, even when Remove app was confirmed")
    func notOffered() async {
        let page = Fixtures.live(shareOffered: false, removeOffered: false)
        let (model, owner, _, _, _) = await loaded(page)
        await model.perform(.shareOn)
        await model.perform(.shareOff)
        await model.perform(.removeApp)
        await model.confirmRemove()
        #expect(owner.calls.isEmpty)
        #expect(!model.isConfirmingRemove)
        // Confirmed, then the next read withdraws the offer: nothing is sent.
        let (later, laterOwner, _, _, _) = await loaded(Fixtures.live())
        await later.perform(.removeApp)
        #expect(later.isConfirmingRemove)
        await later.update(page: Fixtures.live(pending: .remove))
        await later.confirmRemove()
        #expect(laterOwner.calls.isEmpty)
    }

    @Test("every button has a label in the PRD's words and a VoiceOver label")
    func buttonWords() {
        let words = LiveAppButton.allCases.map { LiveAppWords.label($0, shared: false) }
        #expect(words == [
            "Approve deploy", "Stop", "Waive", "Try again", "Return for rework", "Open", "Copy", "Share", "Share",
            "Make private", "Rename", "Remove app",
        ])
        #expect(LiveAppWords.label(.copyLink, shared: true) == "Copy link")
        for button in LiveAppButton.allCases {
            #expect(!LiveAppWords.accessibilityLabel(button, shared: false).isEmpty)
        }
        #expect(LiveAppWords.accessibilityLabel(.copyLink, shared: false) == "Copy the app's address")
        #expect(LiveAppWords.accessibilityLabel(.shareOn, shared: false)
            == "Share: off. Turn on to let anyone with the link open the app")
        #expect(LiveAppWords.accessibilityLabel(.shareOff, shared: true) == "Share: on. Turn off to make the app private")
    }

    // MARK: the commands

    private func loaded(
        _ page: TaskPage, app: Result<HostedApp, HostingError>? = nil
    ) async -> (LiveAppCardModel, FakeOwnerAPI, FakeHosting?, Locked<[String]>, Locked<[URL]>) {
        let owner = FakeOwnerAPI()
        let ok: @Sendable (UUID, IdempotencyKey) async throws -> PlainOutcome = { _, key in
            TaskScreenFixtures.plain(.waiveAction, key: key)
        }
        owner.script {
            $0.approveAction = ok
            $0.submitSolution = { _, key in TaskScreenFixtures.plain(.approveAction, key: key) }
            $0.waiveAction = ok
            $0.stopAction = ok
            $0.retrySnapshot = ok
            $0.retryBuild = ok
            $0.retryDeploy = ok
            $0.removeApp = ok
            $0.setAppShare = { _, _, key in TaskScreenFixtures.plain(.setAppShare, key: key) }
            $0.returnForRework = { _, _, key in TaskScreenFixtures.plain(.returnForRework, key: key) }
        }
        let hosting = app.map { FakeHosting($0) }
        let copied = Locked<[String]>([])
        let opened = Locked<[URL]>([])
        let model = LiveAppCardModel(
            api: owner, hosting: hosting, copy: { text in copied.update { $0.append(text) } },
            openURL: { url in opened.update { $0.append(url) } })
        await model.update(page: page)
        return (model, owner, hosting, copied, opened)
    }

    @Test("each button sends its owner command for this task's Deploy a live app")
    func commands() async throws {
        let action = Fixtures.actionID.contractString
        let task = Fixtures.taskID.contractString
        let revision: JSONValue = .number(Double(Fixtures.revision))
        let plain: JSONValue = .object(["live_app_revision": revision])
        // A failed step with no open item to name: the plain call, with the card's revision.
        func unnamed(_ step: LiveApp.Step, _ cause: String, _ hold: HoldReason, _ action: ActionState) -> TaskPage {
            Fixtures.page(
                Fixtures.liveApp(step, cause: cause), action: Fixtures.action(action), holds: [Fixtures.hold(hold)],
                started: action == .started)
        }
        let cases: [(TaskPage, LiveAppButton, ContractOperation, String, ((TaskPage) -> JSONValue?)?)] = [
            (Fixtures.snapshotFailed(.copyFailed), .tryAgain, .retrySnapshot, task,
             { Self.itemBody($0, .snapshotFailed, "try_again") }),
            (Fixtures.snapshotFailed(.copyFailed), .waive, .waiveAction, action,
             { Self.itemBody($0, .snapshotFailed, "waive") }),
            (Fixtures.buildUnavailable(.dockerNotRunning), .tryAgain, .retryBuild, action,
             { Self.itemBody($0, .buildUnavailable, "try_again") }),
            (Fixtures.buildUnavailable(.dockerNotRunning), .waive, .waiveAction, action,
             { Self.itemBody($0, .buildUnavailable, "waive") }),
            (Fixtures.deployFailed(.pushFailed), .tryAgain, .retryDeploy, action,
             { Self.itemBody($0, .deployFailed, "try_again") }),
            (Fixtures.deployFailed(.pushFailed), .waive, .waiveAction, action,
             { Self.itemBody($0, .deployFailed, "waive") }),
            // No open item to name while the deploy runs: the plain call.
            (Fixtures.deploying(.upload), .waive, .waiveAction, action, { _ in plain }),
            (unnamed(.failed, SnapshotFailureCause.copyFailed.rawValue, .snapshotFailed, .contracted), .tryAgain,
             .retrySnapshot, task, { _ in plain }),
            (unnamed(.failed, BuildUnavailableCause.dockerNotRunning.rawValue, .buildUnavailable, .awaitingBuild),
             .tryAgain, .retryBuild, action, { _ in plain }),
            (unnamed(.failed, DeployFailureCause.pushFailed.rawValue, .deployFailed, .started), .tryAgain,
             .retryDeploy, action, { _ in plain }),
            (Fixtures.waitingForApproval, .approveDeploy, .approveAction, action, { _ in .object(["binding": .object([
                "item_id": .string(Fixtures.approvalItem.id.contractString), "revision": .number(2),
                "choice": .string("approve"), "shown_values": .object(["image_digest": .string(Fixtures.digest)]),
            ]), "live_app_revision": revision]) }),
            (Fixtures.waitingForApproval, .stop, .stopAction, action, { _ in .object(["binding": .object([
                "item_id": .string(Fixtures.approvalItem.id.contractString), "revision": .number(2),
                "choice": .string("stop"), "shown_values": .object(["image_digest": .string(Fixtures.digest)]),
            ]), "live_app_revision": revision]) }),
            (Fixtures.live(), .shareOn, .setAppShare, action,
             { _ in .object(["shared": .bool(true), "live_app_revision": revision]) }),
            (Fixtures.live(shared: true), .shareOff, .setAppShare, action,
             { _ in .object(["shared": .bool(false), "live_app_revision": revision]) }),
            // Return for rework opens its criteria selector first: see reworkOpensTheCriteriaSelector.
            (Fixtures.stopped(.manifestInvalid), .waive, .waiveAction, action,
             { Self.itemBody($0, .stoppedAction, "waive") }),
        ]
        for (page, button, operation, id, body) in cases {
            let (model, owner, _, _, _) = await loaded(page)
            #expect(model.card?.buttons.contains(button) == true, "\(operation) is offered")
            await model.perform(button)
            let call = try #require(owner.calls.last, "\(button)")
            #expect(call.operation == operation, "\(button)")
            #expect(call.path == ["id": id], "\(button)")
            if let body { #expect(call.body == body(page), "\(operation)") }
            #expect(model.failure == nil)
        }
    }

    @Test("Share on and Share off send Set app share with the new value (FR-187)")
    func share() async throws {
        let (privateModel, owner, _, _, _) = await loaded(Fixtures.live())
        await privateModel.perform(.shareOn)
        let on = try #require(owner.calls.last)
        #expect(on.operation == .setAppShare)
        #expect(on.path == ["id": Fixtures.actionID.contractString])
        #expect(on.body == .object(["shared": .bool(true), "live_app_revision": .number(Double(Fixtures.revision))]))

        let (sharedModel, sharedOwner, _, _, _) = await loaded(Fixtures.live(shared: true))
        await sharedModel.perform(.shareOff)
        #expect(sharedOwner.calls.last?.body
            == .object(["shared": .bool(false), "live_app_revision": .number(Double(Fixtures.revision))]))
    }

    @Test("a Share change with no confirmed result says so and offers Make private, which sends Share off (FR-187)")
    func shareUnconfirmed() async throws {
        let page = Fixtures.live(shareUnconfirmed: true, makePrivateOffered: true, state: .finishing)
        let (model, owner, _, _, _) = await loaded(page)
        #expect(model.card?.headline == LiveAppCopy.liveUnconfirmed.text)
        #expect(model.card?.buttons == [.open, .copyLink, .shareOn, .makePrivate, .removeApp])
        await model.perform(.makePrivate)
        let call = try #require(owner.calls.last)
        #expect(call.operation == .setAppShare)
        #expect(call.body == .object(["shared": .bool(false), "live_app_revision": .number(Double(Fixtures.revision))]))
        // The toggle already offers Share off: no second button for the same command.
        let on = card(Fixtures.live(shared: true, shareUnconfirmed: true, makePrivateOffered: true))
        #expect(on?.buttons == [.open, .copyLink, .shareOff, .removeApp])
        #expect(on?.headline == LiveAppCopy.liveUnconfirmed.text)
    }

    @Test("a cancelled task's app offers Make private and never Share on (FR-187)")
    func cancelledMakePrivate() async throws {
        let page = Fixtures.live(
            shareOffered: false, removeOffered: true, shareUnconfirmed: true, makePrivateOffered: true,
            state: .cancelled)
        let (model, owner, _, _, _) = await loaded(page)
        #expect(model.card?.buttons == [.open, .copyLink, .makePrivate, .removeApp])
        await model.perform(.shareOn)
        #expect(owner.calls.isEmpty)
        await model.perform(.makePrivate)
        #expect(owner.calls.last?.operation == .setAppShare)
    }

    @Test("Make private is sent only when the server offers it")
    func makePrivateNotOffered() async {
        let (model, owner, _, _, _) = await loaded(Fixtures.live())
        #expect(model.card?.buttons.contains(.makePrivate) == false)
        await model.perform(.makePrivate)
        #expect(owner.calls.isEmpty)
    }

    @Test("a hosting read that says the app is shared is what the card shows, whatever the task page says (FR-187)")
    func hostingSaysShared() {
        // The helper's result was lost: the page says private, hosting says shared.
        let lost = Fixtures.live(shareUnconfirmed: true, makePrivateOffered: true)
        let shown = card(lost, app: Fixtures.app(shared: true))
        #expect(shown?.shared == true && shown?.details?.shared == true)
        #expect(shown?.headline == LiveAppCopy.liveShared.text)
        #expect(shown?.buttons == [.open, .copyLink, .shareOff, .removeApp])
        // Cancelled: the server offers no toggle, and Make private stays.
        let cancelled = Fixtures.live(
            shareOffered: false, removeOffered: true, shareUnconfirmed: true, makePrivateOffered: true,
            state: .cancelled)
        let after = card(cancelled, app: Fixtures.app(shared: true))
        #expect(after?.headline == LiveAppCopy.liveShared.text)
        #expect(after?.buttons == [.open, .copyLink, .makePrivate, .removeApp])
        // A read of an app that is not live says nothing about sharing.
        #expect(card(Fixtures.live(), app: Fixtures.app(.removing, shared: true))?.shared == false)
        // A hosting read that says private does not hide a Share on the page records.
        #expect(card(Fixtures.live(shared: true), app: Fixtures.app(shared: false))?.shared == true)
    }

    @Test("Remove app asks first and sends nothing; once confirmed it sends Remove app")
    func removeApp() async throws {
        let (model, owner, _, _, _) = await loaded(Fixtures.live())
        await model.perform(.removeApp)
        #expect(model.isConfirmingRemove)
        #expect(owner.calls.isEmpty)
        model.dismissRemove()
        #expect(!model.isConfirmingRemove)
        await model.perform(.removeApp)
        await model.confirmRemove()
        #expect(!model.isConfirmingRemove)
        let call = try #require(owner.calls.last)
        #expect(call.operation == .removeApp)
        #expect(call.path == ["id": Fixtures.actionID.contractString])
        #expect(call.body == .object(["live_app_revision": .number(Double(Fixtures.revision))]))
        #expect(LiveAppCopy.removeQuestion.text == "Remove this app?")
        #expect(LiveAppCopy.removeExplanation.text
            == "The app, its database and its images are taken down. This can't be undone.")
    }

    @Test("waiting for approval offers Stop, never Waive, which its approval hold refuses (FR-181)")
    func waitingForApprovalStops() async throws {
        let (model, owner, _, _, _) = await loaded(Fixtures.waitingForApproval)
        #expect(model.card?.buttons.contains(.waive) == false)
        await model.perform(.waive)
        #expect(owner.calls.isEmpty)
        await model.perform(.stop)
        let call = try #require(owner.calls.last)
        #expect(call.operation == .stopAction)
        #expect(call.path == ["id": Fixtures.actionID.contractString])
        #expect(call.body == Self.bindingBody(Fixtures.approvalItem, revision: 2, digest: Fixtures.digest, choice: "stop"))
        #expect(model.failure == nil)
    }

    @Test("a Share or Remove app still being made says so and is not offered again (FR-187)")
    func pendingChange() {
        let cases: [(LiveApp.Pending, Bool, String)] = [
            (.shareOn, false, "Making it shared…"),
            (.shareOff, true, "Making it private…"),
            (.remove, false, "Removing the app…"),
            (.remove, true, "Removing the app…"),
        ]
        for (pending, shared, headline) in cases {
            let made = card(Fixtures.live(shared: shared, pending: pending))
            #expect(made?.headline == headline, "\(pending)")
            #expect(made?.buttons == [.open, .copyLink], "\(pending)")
            #expect(made?.details?.pending == pending)
        }
        // With no change pending, the live app reads as before.
        #expect(card(Fixtures.live(shared: true))?.headline == "Online. Anyone with the link can open it.")
    }

    @Test("Remove app is offered after a deploy whose receipt failed its check, and no other failure (FR-178)")
    func removeAfterReceiptFailed() async throws {
        for cause in DeployFailureCause.allCases where cause != .receiptInvalid && cause != .approvedImageUnavailable {
            #expect(card(Fixtures.deployFailed(cause))?.buttons == [.tryAgain, .waive], "\(cause)")
        }
        #expect(card(Fixtures.deployFailed(nil))?.buttons == [.tryAgain, .waive])
        // While that Remove app is being made, it is not offered again.
        #expect(card(Fixtures.deployFailed(.receiptInvalid, pending: .remove))?.buttons == [.tryAgain, .waive])

        let (model, owner, _, _, _) = await loaded(Fixtures.deployFailed(.receiptInvalid))
        await model.perform(.removeApp)
        #expect(model.isConfirmingRemove)
        #expect(owner.calls.isEmpty)
        await model.confirmRemove()
        let call = try #require(owner.calls.last)
        #expect(call.operation == .removeApp)
        #expect(call.path == ["id": Fixtures.actionID.contractString])
    }

    @Test("Open and Copy use live_app's address in every build, and send no command")
    func openAndCopy() async {
        let (model, owner, _, copied, opened) = await loaded(Fixtures.live())
        await model.perform(.open)
        await model.perform(.copyLink)
        #expect(opened.value == [Self.address])
        #expect(copied.value == [Fixtures.address])
        #expect(owner.calls.isEmpty)
        #expect(model.card?.qrText == Fixtures.address)
    }

    @Test("a button the state does not offer sends nothing")
    func unofferedButton() async {
        let (model, owner, _, _, _) = await loaded(Fixtures.building)
        await model.perform(.waive)
        await model.perform(.tryAgain)
        await model.perform(.removeApp)
        #expect(owner.calls.isEmpty)
        #expect(!model.isConfirmingRemove)
    }

    @Test("Approve deploy names the approval item and the digest the card shows, never the action alone (FR-176)")
    func approveNamesTheShownDigest() async throws {
        let (model, owner, _, _, _) = await loaded(Fixtures.waitingForApproval)
        #expect(model.card?.approval == SolutionBinding(
            itemID: Fixtures.approvalItem.id, revision: 2, choice: .approve,
            shownValues: ["image_digest": .string(Fixtures.digest)]))
        await model.perform(.approveDeploy)
        let call = try #require(owner.calls.last)
        #expect(call.operation == .approveAction)
        #expect(call.body == Self.bindingBody(Fixtures.approvalItem, revision: 2, digest: Fixtures.digest, choice: "approve"))
    }

    @Test("waiting for approval before its approval item opens says the rules are checking, with no Approve deploy or Stop")
    func checksRunBeforeApproval() async throws {
        // The deploy is requested while a rule's check still runs: no approval item yet.
        let checking = Fixtures.page(
            Fixtures.liveApp(.waitingForApproval), action: Fixtures.action(.requested),
            holds: [Fixtures.hold(.ownerApproval)], events: Array(Fixtures.waitingForApproval.events.dropFirst()))
        let (model, owner, _, _, _) = await loaded(checking)
        #expect(model.card?.approval == nil)
        #expect(model.card?.buttons == [])
        #expect(model.card?.headline == "Your rules are checking this deploy before it asks for your approval.")
        await model.perform(.approveDeploy)
        await model.perform(.stop)
        #expect(owner.calls.isEmpty)
        #expect(model.failure == nil)

        // Once the approval item opens, Approve deploy and Stop are offered as before.
        await model.update(page: Fixtures.waitingForApproval)
        #expect(model.card?.buttons == [.approveDeploy, .stop])
        #expect(model.card?.headline == "Built on this Mac. It goes online when you approve it.")
    }

    @Test("Remove app confirms only the item it was clicked on: a new item while it asks closes the question")
    func removeConfirmationKeepsItsItem() async throws {
        let first = Fixtures.waivedTeardownFailed
        let (model, owner, _, _, _) = await loaded(first)
        await model.perform(.removeApp)
        #expect(model.isConfirmingRemove)
        // Another read of the same item at the same revision keeps the question,
        // and the confirmation sends the item it was clicked on.
        await model.update(page: first)
        #expect(model.isConfirmingRemove)
        await model.confirmRemove()
        #expect(owner.calls.last?.body == Self.itemBody(first, .appChangeFailed, "try_again"))

        // Another client's retry failed meanwhile: a new item, Remove app still offered.
        await model.perform(.removeApp)
        let second = Fixtures.waivedTeardownFailed
        #expect(second.inboxItems[0].id != first.inboxItems[0].id)
        await model.update(page: second)
        #expect(model.card?.buttons == [.removeApp])
        #expect(!model.isConfirmingRemove)
        await model.confirmRemove()
        #expect(owner.calls.count == 1)

        // The same item at its next revision closes the question too.
        await model.perform(.removeApp)
        var revised = second.inboxItems[0]
        revised.revision = 2
        await model.update(page: Fixtures.page(
            second.liveApp, action: Fixtures.action(.waived), state: .done, items: [revised]))
        #expect(!model.isConfirmingRemove)
        await model.confirmRemove()
        #expect(owner.calls.count == 1)
    }

    /// `page` with its `live_app` at `revision`, all else as it was.
    private static func revised(_ page: TaskPage, to revision: Int) -> TaskPage {
        guard let live = page.liveApp else { return page }
        return Fixtures.page(
            LiveApp(
                actionID: live.actionID, workspaceID: live.workspaceID, step: live.step, helperStep: live.helperStep,
                cause: live.cause, address: live.address, shared: live.shared,
                shareUnconfirmed: live.shareUnconfirmed, pending: live.pending, shareOffered: live.shareOffered,
                makePrivateOffered: live.makePrivateOffered, removeOffered: live.removeOffered, revision: revision),
            action: page.actions.first, state: page.task.state, holds: page.holds, items: page.inboxItems,
            events: Array(page.events.dropFirst()), started: page.anyActionStarted, criteria: page.criteria)
    }

    @Test("a Remove app confirmation for one deploy closes when its receipt arrives, though the action and item are the same (FR-187)")
    func removeConfirmationFollowsTheRevision() async throws {
        // The deploy's receipt failed its check: Remove app takes down that deploy, with no item to name.
        let failed = Fixtures.deployFailed(.receiptInvalid)
        let (model, owner, _, _, _) = await loaded(failed)
        #expect(model.card?.buttons.contains(.removeApp) == true)
        #expect(model.card?.bindings[.removeApp] == nil)
        await model.perform(.removeApp)
        #expect(model.isConfirmingRemove)
        #expect(model.removal?.revision == Fixtures.revision)
        // The same read again keeps the question.
        await model.update(page: failed)
        #expect(model.isConfirmingRemove)
        // A valid receipt arrives: the app is live, Remove app offered for the same action, with no item.
        await model.update(page: Self.revised(Fixtures.live(), to: Fixtures.revision + 1))
        #expect(model.card?.actionID == Fixtures.actionID)
        #expect(model.card?.buttons.contains(.removeApp) == true && model.card?.bindings[.removeApp] == nil)
        #expect(!model.isConfirmingRemove)
        await model.confirmRemove()
        #expect(owner.calls.isEmpty)
    }

    @Test("the criteria selector closes when the card's revision moves on, though the item is the same")
    func reworkSelectorFollowsTheRevision() async throws {
        let stopped = Fixtures.stopped(.buildFailed)
        let (model, owner, _, _, _) = await loaded(stopped)
        await model.perform(.returnForRework)
        #expect(model.rework?.revision == Fixtures.revision)
        await model.update(page: stopped)
        #expect(model.rework != nil)
        await model.update(page: Self.revised(stopped, to: Fixtures.revision + 1))
        #expect(model.rework == nil)
        await model.confirmRework()
        #expect(owner.calls.isEmpty)
    }

    @Test("a click sends the revision of the card it was made on, though a newer read arrived before it was sent")
    func clickSendsItsCardsRevision() async throws {
        let failed = Fixtures.deployFailed(.pushFailed)
        let (model, owner, _, _, _) = await loaded(failed)
        let shown = try #require(model.card)
        await model.update(page: Self.revised(failed, to: Fixtures.revision + 3))
        await model.perform(.tryAgain, on: shown)
        #expect(owner.calls.last?.body == Self.itemBody(failed, .deployFailed, "try_again"))
        #expect(owner.calls.last?.body?["live_app_revision"] == .number(Double(Fixtures.revision)))
    }

    @Test("Remove app sends the removal the owner confirmed, though the dialog already cleared it, with its revision")
    func confirmSendsTheCapturedRemoval() async throws {
        let (model, owner, _, _, _) = await loaded(Fixtures.live())
        await model.perform(.removeApp)
        let removal = try #require(model.removal)
        // SwiftUI's dismissal clears the presented value before the button's action runs.
        model.dismissRemove()
        await model.confirmRemove(removal)
        let call = try #require(owner.calls.last)
        #expect(call.operation == .removeApp)
        #expect(call.body == .object(["live_app_revision": .number(Double(Fixtures.revision))]))
    }

    @Test("Return for rework opens Needs you's criteria selector with the recommended criteria, and sends the owner's choice for the item clicked on")
    func reworkOpensTheCriteriaSelector() async throws {
        let recommended = Criterion(
            id: UUID(uuidString: "d6d6d6d6-6666-4666-8666-d6d6d6d6d6d6")!, taskID: Fixtures.taskID, position: 2,
            text: "It lists the to-dos", kind: .build, state: .open)
        let review = Criterion(
            id: UUID(uuidString: "d7d7d7d7-7777-4777-8777-d7d7d7d7d7d7")!, taskID: Fixtures.taskID, position: 3,
            text: "A reviewer checked it", kind: .review, state: .open)
        func stopped() -> TaskPage {
            var item = Fixtures.held(.stoppedAction, choices: [.waive, .returnForRework, .cancel])
            item.solutions = [
                InboxSolution(choice: .waive, text: "Waive"),
                InboxSolution(
                    choice: .returnForRework, text: "Return for rework",
                    shownValues: ["criterion_ids": .array([.string(recommended.id.contractString)])], recommended: true),
                InboxSolution(choice: .cancel, text: "Cancel"),
            ]
            return Fixtures.page(
                Fixtures.liveApp(.failed, cause: DeployStopCause.buildFailed.rawValue), action: Fixtures.action(.stopped),
                holds: [Fixtures.hold(.actionStopped)], items: [item], events: [Fixtures.event(.actionStopped, seq: 9)],
                criteria: [Fixtures.criterion, recommended, review])
        }
        let page = stopped()
        let (model, owner, _, _, _) = await loaded(page)
        let binding = try #require(model.card?.bindings[.returnForRework])
        await model.perform(.returnForRework)
        #expect(owner.calls.isEmpty)
        let rework = try #require(model.rework)
        #expect(rework.binding == binding)
        // The selector Needs you opens for the same solution: build criteria, the recommended one chosen.
        #expect(rework.selection == ReworkSelection(page: page, binding: binding))
        #expect(rework.selection.criteria.map(\.id) == [Fixtures.criterionID, recommended.id])
        #expect(rework.selection.selected == [recommended.id])

        // The owner adds a criterion, then confirms.
        model.rework?.selection.selected.insert(Fixtures.criterionID)
        await model.confirmRework()
        #expect(model.rework == nil)
        let call = try #require(owner.calls.last)
        #expect(call.operation == .returnForRework)
        #expect(call.path == ["id": Fixtures.taskID.contractString])
        let item = page.inboxItems[0]
        #expect(call.body == .object([
            "criterion_ids": .array([.string(Fixtures.criterionID.contractString), .string(recommended.id.contractString)]),
            "live_app_revision": .number(Double(Fixtures.revision)),
            "binding": .object([
                "item_id": .string(item.id.contractString), "revision": .number(1), "choice": .string("return_for_rework"),
                "shown_values": .object(["criterion_ids": .array([.string(recommended.id.contractString)])]),
            ]),
        ]))

        // A new item while the selector is open closes it, and nothing more is sent.
        await model.perform(.returnForRework)
        #expect(model.rework != nil)
        await model.update(page: stopped())
        #expect(model.rework == nil)
        await model.confirmRework()
        #expect(owner.calls.count == 1)
    }

    @Test("a refusal's reason, such as a card that changed, is the card's failure line")
    func refusalReasonShown() async throws {
        let reason = "The Live app card changed after you chose this, so nothing was done. Look at the card again and choose."
        let (model, owner, _, _, _) = await loaded(Fixtures.deployFailed(.pushFailed))
        owner.script { $0.submitSolution = { _, _ in
            throw LeverageClientError.refused(Refusal(code: .invalidState, ruleID: nil, reason: reason))
        } }
        await model.perform(.tryAgain)
        #expect(model.failureLine == reason)
        owner.script { $0.submitSolution = { _, _ in
            throw LeverageClientError.refused(Refusal(code: .invalidState, ruleID: nil, reason: nil))
        } }
        await model.perform(.tryAgain)
        #expect(model.failureLine == ShellCopy.refusalInvalidState.text, "no reason: the general line")
    }

    @Test("a command keeps its key only for the same body: a retry reuses it, the item's next revision gets a new one")
    func keysFollowTheWholeCommand() async throws {
        let failed = Fixtures.deployFailed(.pushFailed)
        let (model, owner, _, _, _) = await loaded(failed)
        owner.script { $0.submitSolution = { _, _ in throw URLError(.networkConnectionLost) } }
        await model.perform(.tryAgain)
        await model.perform(.tryAgain)
        let kept = try #require(owner.calls.first?.key)
        #expect(owner.calls.map(\.key) == [kept, kept])
        var revised = failed.inboxItems[0]
        revised.revision = 2
        await model.update(page: Fixtures.page(
            failed.liveApp, action: Fixtures.action(.started), holds: failed.holds, items: [revised],
            events: Array(failed.events.dropFirst()), started: true))
        await model.perform(.tryAgain)
        let next = try #require(owner.calls.last?.key)
        #expect(next != kept)

        // Approve deploy and Stop the same way.
        let (approving, approvingOwner, _, _, _) = await loaded(Fixtures.waitingForApproval)
        approvingOwner.script { $0.submitSolution = { _, _ in throw URLError(.networkConnectionLost) } }
        await approving.perform(.approveDeploy)
        await approving.perform(.approveDeploy)
        await approving.perform(.stop)
        let approveKey = try #require(approvingOwner.calls.first?.key)
        #expect(approvingOwner.calls[1].key == approveKey)
        #expect(approvingOwner.calls[2].key != approveKey)
        var nextApproval = Fixtures.approvalItem
        nextApproval.revision = 3
        let waiting = Fixtures.waitingForApproval
        await approving.update(page: Fixtures.page(
            waiting.liveApp, action: Fixtures.action(.requested), holds: waiting.holds, items: [nextApproval],
            events: Array(waiting.events.dropFirst())))
        await approving.perform(.approveDeploy)
        let revisedKey = try #require(approvingOwner.calls.last?.key)
        #expect(revisedKey != approveKey)
    }

    /// The body of a command that names the page's open `kind` item, at its revision, for `choice`.
    static func itemBody(
        _ page: TaskPage, _ kind: NeedsYouItem, _ choice: String, extra: [String: JSONValue] = [:]
    ) -> JSONValue {
        let item = page.inboxItems.first { $0.kind == kind }!
        var body = extra
        body["live_app_revision"] = page.liveApp?.revision.map { .number(Double($0)) }
        body["binding"] = .object([
            "item_id": .string(item.id.contractString), "revision": .number(Double(item.revision!)),
            "choice": .string(choice), "shown_values": .object([:]),
        ])
        return .object(body)
    }

    @Test("a Waive clicked on the Build not possible card names that item, so the server refuses it once a retry has started")
    func staleWaiveNamesItsItem() async throws {
        let unavailable = Fixtures.buildUnavailable(.dockerNotRunning)
        let (model, owner, _, _, _) = await loaded(unavailable)
        let oldCard = try #require(model.card)
        await model.update(page: Fixtures.building)
        await model.perform(.waive, on: oldCard)
        let call = try #require(owner.calls.last)
        #expect(call.operation == .waiveAction)
        #expect(call.path == ["id": Fixtures.actionID.contractString])
        #expect(call.body == Self.itemBody(unavailable, .buildUnavailable, "waive"))
    }

    @Test("Remove app after a failed teardown names the app change failed item's Try again")
    func removeAppNamesItsItem() async throws {
        for page in [Fixtures.waivedTeardownFailed, Fixtures.cancelledTeardownFailed] {
            let (model, owner, _, _, _) = await loaded(page)
            await model.perform(.removeApp)
            await model.confirmRemove()
            let call = try #require(owner.calls.last)
            #expect(call.operation == .removeApp)
            #expect(call.path == ["id": Fixtures.actionID.contractString])
            #expect(call.body == Self.itemBody(page, .appChangeFailed, "try_again"))
        }
    }

    @Test("Remove app confirms the teardown named by the card in either failure order")
    func removeAppUsesPreferredTeardown() async throws {
        let current = Fixtures.held(.appChangeFailed, choices: [.tryAgain, .openTask, .other])
        let earlier = Fixtures.held(.appChangeFailed, choices: [.tryAgain, .openTask, .other])
        let original = Fixtures.liveApp(.waived, removeOffered: true)
        let data = try JSONEncoder().encode(original)
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields["remove_retry_item_id"] = current.id.contractString
        let live = try JSONDecoder().decode(LiveApp.self, from: JSONSerialization.data(withJSONObject: fields))
        let expected = Fixtures.page(live, items: [current])
        for items in [[current, earlier], [earlier, current]] {
            let page = Fixtures.page(live, action: Fixtures.action(.waived), state: .done, items: items)
            let (model, owner, _, _, _) = await loaded(page)
            await model.perform(.removeApp)
            await model.confirmRemove()
            #expect(owner.calls.last?.body == Self.itemBody(expected, .appChangeFailed, "try_again"))
        }
    }

    /// The binding a card waiting for approval sends for `choice`.
    static func bindingBody(
        _ item: InboxItem, revision: Int, digest: String, choice: String, liveAppRevision: Int = Fixtures.revision
    ) -> JSONValue {
        .object(["binding": .object([
            "item_id": .string(item.id.contractString), "revision": .number(Double(revision)),
            "choice": .string(choice), "shown_values": .object(["image_digest": .string(digest)]),
        ]), "live_app_revision": .number(Double(liveAppRevision))])
    }

    @Test("a click on the card shown for one image sends that image, though the next image loaded before it was sent (FR-176)")
    func clickKeepsTheShownImage() async throws {
        let (model, owner, _, _, _) = await loaded(Fixtures.waitingForApproval)
        let shown = try #require(model.card)
        await model.update(page: Fixtures.waitingForNextApproval)
        #expect(model.card?.approval?.itemID == Fixtures.nextApprovalItem.id)

        await model.perform(.approveDeploy, on: shown)
        let approve = try #require(owner.calls.last)
        #expect(approve.operation == .approveAction)
        #expect(approve.body == Self.bindingBody(Fixtures.approvalItem, revision: 2, digest: Fixtures.digest, choice: "approve"))

        await model.perform(.stop, on: shown)
        let stop = try #require(owner.calls.last)
        #expect(stop.operation == .stopAction)
        #expect(stop.body == Self.bindingBody(Fixtures.approvalItem, revision: 2, digest: Fixtures.digest, choice: "stop"))
        #expect(owner.calls.allSatisfy { $0.body != Self.bindingBody(
            Fixtures.nextApprovalItem, revision: 1, digest: Fixtures.nextDigest, choice: "approve") })
    }

    @Test("a refused command says why on the card and keeps the card as it was")
    func refused() async {
        let (model, owner, _, _, _) = await loaded(Fixtures.waitingForApproval)
        owner.script {
            $0.submitSolution = { _, _ in throw TransportError(code: .notFound, message: "made up") }
        }
        await model.perform(.approveDeploy)
        #expect(model.failure == ShellCopy.transport(.notFound))
        #expect(model.card?.state == .waitingForApproval(digest: Fixtures.digest))
        #expect(!model.isBusy)
    }

    // MARK: the hosted read, for a full database only

    @Test("the hosted app is read with live_app's workspace, only once the app is live")
    func readsTheApp() async {
        let (_, _, hosting, _, _) = await loaded(Fixtures.live(), app: .success(Fixtures.app()))
        #expect(hosting?.reads.value.map(\.0) == [Fixtures.workspaceID])
        #expect(hosting?.reads.value.map(\.1) == [Fixtures.taskID])
        for page in [Fixtures.building, Fixtures.deploying(nil), Fixtures.removed, Fixtures.waived] {
            let (_, _, early, _, _) = await loaded(page, app: .success(Fixtures.app()))
            #expect(early?.reads.value.isEmpty == true)
        }
    }

    @Test("the hosted read gives only a full database: never the address or Share")
    func hostedReadOnlyForDatabase() async {
        let (full, _, _, _, _) = await loaded(Fixtures.live(), app: .success(Fixtures.app(databaseFull: true)))
        #expect(full.card?.state == .live(LiveAppDetails(address: Self.address, shared: false, databaseFull: true)))
        // A hosted read that disagrees about Share or says removed changes nothing.
        let (other, _, _, _, _) = await loaded(Fixtures.live(), app: .success(Fixtures.app(.removed, shared: true)))
        #expect(other.card?.state == .live(LiveAppDetails(address: Self.address, shared: false, databaseFull: false)))
        let (none, _, _, _, _) = await loaded(Fixtures.live())
        #expect(none.card?.state == .live(LiveAppDetails(address: Self.address, shared: false, databaseFull: false)))
        #expect(none.card?.buttons == [.open, .copyLink, .shareOn, .removeApp])
    }

    @Test("a read that cannot reach the hosting service keeps the full database it knew")
    func unreachable() async {
        let (model, _, hosting, _, _) = await loaded(Fixtures.live(), app: .success(Fixtures.app(databaseFull: true)))
        hosting?.answer.value = .failure(.unreachable)
        await model.update(page: Fixtures.live())
        #expect(model.card?.details?.databaseFull == true)
        hosting?.answer.value = .failure(.refused(status: 404, code: "not_found"))
        await model.update(page: Fixtures.live())
        #expect(model.card?.details?.databaseFull == false)
    }

    @Test("a hosting read that said shared is not kept past a newer result of the deploy (FR-187)")
    func staleSharedRead() async {
        // The page says private, the hosting service shared: a lost result.
        let lost = Fixtures.live(shareUnconfirmed: true, makePrivateOffered: true)
        let (model, _, hosting, _, _) = await loaded(lost, app: .success(Fixtures.app(shared: true, databaseFull: true)))
        #expect(model.card?.shared == true)
        // Unreachable, the card unchanged: what was read is kept.
        hosting?.answer.value = .failure(.unreachable)
        await model.update(page: lost)
        #expect(model.card?.shared == true)
        // A Share off is confirmed since, a newer revision of the card: the
        // earlier read no longer says the app is shared.
        let confirmed = Self.revised(Fixtures.live(), to: Fixtures.revision + 1)
        await model.update(page: confirmed)
        #expect(model.card?.shared == false)
        #expect(model.card?.buttons == [.open, .copyLink, .shareOn, .removeApp])
        #expect(model.card?.details?.databaseFull == true, "the rest of the read is kept while the service cannot be reached")
        // A read made at this revision counts again.
        hosting?.answer.value = .success(Fixtures.app(shared: true))
        await model.update(page: confirmed)
        #expect(model.card?.shared == true)
    }

    @Test("an earlier hosting read that answers after a later one changes nothing, now or at the next read (FR-187)")
    func overlappingReads() async throws {
        let page = Fixtures.live(shareUnconfirmed: true, makePrivateOffered: true)
        let (model, _, read, _, _) = await loaded(page, app: .success(Fixtures.app(shared: true)))
        let hosting = try #require(read)
        // A read that took "shared" and has not answered yet.
        let (waiting, release) = AsyncStream<Void>.makeStream()
        hosting.hold.value = { for await _ in waiting { break } }
        let earlier = Task { await model.update(page: page) }
        while hosting.reads.value.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        // A later read of the same page finds the app private.
        hosting.hold.value = nil
        hosting.answer.value = .success(Fixtures.app(shared: false))
        await model.update(page: page)
        #expect(model.card?.shared == false)
        release.yield()
        await earlier.value
        #expect(model.card?.shared == false, "the earlier answer is not shown")
        // Nor kept: with the service out of reach the later read still stands.
        hosting.answer.value = .failure(.unreachable)
        await model.update(page: page)
        #expect(model.card?.shared == false)
        // An earlier read that fails late does not drop what the later one read.
        let (failing, fail) = AsyncStream<Void>.makeStream()
        hosting.answer.value = .failure(.refused(status: 500, code: "internal"))
        hosting.hold.value = { for await _ in failing { break } }
        let refused = Task { await model.update(page: page) }
        while hosting.reads.value.count < 5 { try await Task.sleep(for: .milliseconds(5)) }
        hosting.hold.value = nil
        hosting.answer.value = .success(Fixtures.app(shared: false, databaseFull: true))
        await model.update(page: page)
        fail.yield()
        await refused.value
        #expect(model.card?.details?.databaseFull == true)
        hosting.answer.value = .failure(.unreachable)
        await model.update(page: page)
        #expect(model.card?.details?.databaseFull == true)
    }

    @Test("the task page builds the card from its read")
    func onTaskPage() async {
        let owner = FakeOwnerAPI()
        owner.script { $0.task = { _ in Fixtures.live(shared: true) } }
        let hosting = FakeHosting(.success(Fixtures.app(databaseFull: true)))
        let model = TaskPageModel(taskID: Fixtures.taskID, api: owner, noteRead: { _ in }, hosting: hosting)
        await model.load()
        #expect(model.liveApp.card?.state == .live(LiveAppDetails(
            address: Self.address, shared: true, databaseFull: true)))
        let plain = TaskPageModel(taskID: Fixtures.taskID, api: FakeOwnerAPI(), noteRead: { _ in })
        #expect(plain.liveApp.card == nil)
    }
}
