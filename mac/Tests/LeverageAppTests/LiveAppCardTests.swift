import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

private typealias Fixtures = LiveAppFixtures

/// The Live app card (FR-181, FR-187, HA-16): its state from the task's read
/// and the hosted app, its words, and the command each button sends.
@MainActor
@Suite("Live app card")
struct LiveAppCardTests {
    private func card(_ page: TaskPage, app: HostedApp? = nil, deployStep: HostedDeploy.Step? = nil) -> LiveAppCard? {
        LiveAppCard.make(page: page, app: app, deployStep: deployStep)
    }

    // MARK: the state

    @Test("a task with no Deploy a live app has no card")
    func noCard() {
        #expect(card(Fixtures.page(nil)) == nil)
        #expect(card(Fixtures.page(Fixtures.action(.requested, kind: .publish))) == nil)
    }

    @Test("each read puts the card in its state")
    func states() {
        let cases: [(TaskPage, HostedApp?, LiveAppState)] = [
            (Fixtures.waitingForReview, nil, .waitingForReview),
            (Fixtures.snapshotFailed(.copyFailed), nil, .snapshotFailed(.copyFailed)),
            (Fixtures.buildUnavailable(.dockerNotRunning), nil, .buildNotPossible(.dockerNotRunning)),
            (Fixtures.building, nil, .working(step: .build, since: Fixtures.start, deployStarted: false)),
            (Fixtures.waitingForApproval, nil, .waitingForApproval(digest: Fixtures.digest)),
            (Fixtures.approved, nil,
             .working(step: .upload, since: Fixtures.start.addingTimeInterval(100), deployStarted: false)),
            (Fixtures.started, nil,
             .working(step: .upload, since: Fixtures.start.addingTimeInterval(110), deployStarted: true)),
            (Fixtures.deployFailed(.healthCheckFailed), nil, .failedAfterStart(step: .check, cause: .healthCheckFailed)),
            (Fixtures.stopped(), nil, .failedBeforeStart(step: .build, reason: .unknown)),
            (Fixtures.stopped(byOwner: true, imageRecorded: true), nil, .failedBeforeStart(step: .upload, reason: .byOwner)),
            (Fixtures.done, nil, .live(LiveAppDetails(address: nil, shared: nil, databaseFull: false))),
            (Fixtures.done, Fixtures.app(), .live(LiveAppDetails(
                address: URL(string: Fixtures.address), shared: false, databaseFull: false))),
            (Fixtures.done, Fixtures.app(shared: true), .live(LiveAppDetails(
                address: URL(string: Fixtures.address), shared: true, databaseFull: false))),
            (Fixtures.done, Fixtures.app(databaseFull: true), .live(LiveAppDetails(
                address: URL(string: Fixtures.address), shared: false, databaseFull: true))),
            (Fixtures.done, Fixtures.app(.removed), .noAppLeft(.removed)),
            (Fixtures.done, Fixtures.app(.removing), .noAppLeft(.removed)),
            (Fixtures.waived, nil, .noAppLeft(.waived)),
            // Waiving a later deploy leaves an earlier version live (FR-180).
            (Fixtures.waived, Fixtures.app(), .live(LiveAppDetails(
                address: URL(string: Fixtures.address), shared: false, databaseFull: false))),
        ]
        for (page, app, expected) in cases {
            #expect(card(page, app: app)?.state == expected, "\(expected)")
        }
    }

    private func withEvents(_ page: TaskPage, _ more: [EventRecord]) -> TaskPage {
        Fixtures.page(
            page.actions.first, state: page.task.state, holds: page.holds, items: page.inboxItems,
            events: Array(page.events.dropFirst()) + more, started: page.anyActionStarted)
    }

    @Test("after Remove app the card shows no app left, even with no hosted read, and offers nothing")
    func removedByEvent() {
        let removed = withEvents(Fixtures.done, [Fixtures.event(.appRemoved, seq: 12, at: 300, actorKind: .owner)])
        #expect(card(removed)?.state == .noAppLeft(.removed))
        #expect(card(removed)?.buttons == [])
        // A hosted read that still says live does not bring Share or Remove app back.
        #expect(card(removed, app: Fixtures.app())?.state == .noAppLeft(.removed))
        #expect(card(removed, app: Fixtures.app())?.buttons == [])
    }

    @Test("with no hosted read the latest Share set gives the Share state; a hosted read wins when there is one")
    func shareByEvent() {
        func shareSet(_ shared: Bool, seq: Int) -> EventRecord {
            Fixtures.event(.appShareSet, seq: seq, at: Double(seq), actorKind: .owner, payload: ["shared": .bool(shared)])
        }
        let on = withEvents(Fixtures.done, [shareSet(false, seq: 12), shareSet(true, seq: 13)])
        #expect(card(on)?.state == .live(LiveAppDetails(address: nil, shared: true, databaseFull: false)))
        #expect(card(on)?.buttons == [.shareOff, .removeApp])
        #expect(card(on)?.headline == "Online. Anyone with the link can open it.")
        let off = withEvents(Fixtures.done, [shareSet(true, seq: 12), shareSet(false, seq: 13)])
        #expect(card(off)?.buttons == [.shareOn, .removeApp])
        #expect(card(on, app: Fixtures.app(shared: false))?.state == .live(LiveAppDetails(
            address: URL(string: Fixtures.address), shared: false, databaseFull: false)))
    }

    @Test("a hold the server's timer opened with no cause still shows its state")
    func causeMissing() {
        let page = Fixtures.page(Fixtures.action(.started), holds: [Fixtures.hold(.deployFailed)], started: true)
        #expect(card(page)?.state == .failedAfterStart(step: .check, cause: nil))
        let build = Fixtures.page(Fixtures.action(.awaitingBuild), holds: [Fixtures.hold(.buildUnavailable)])
        #expect(card(build)?.state == .buildNotPossible(nil))
    }

    // MARK: the steps

    @Test("the current step comes from the action's state, and from the deploy's own step once one is known")
    func stepDerivation() {
        #expect(LiveAppCard.step(actionState: .awaitingBuild, deployStep: nil) == .build)
        #expect(LiveAppCard.step(actionState: .approved, deployStep: nil) == .upload)
        #expect(LiveAppCard.step(actionState: .started, deployStep: nil) == .upload)
        #expect(LiveAppCard.step(actionState: .started, deployStep: .image) == .upload)
        #expect(LiveAppCard.step(actionState: .started, deployStep: .database) == .database)
        #expect(LiveAppCard.step(actionState: .started, deployStep: .function) == .database)
        for step in [HostedDeploy.Step.migrate, .healthCheck, .switch, .cleanup, .receipt] {
            #expect(LiveAppCard.step(actionState: .started, deployStep: step) == .check, "\(step)")
        }
        for state in [ActionState.contracted, .requested, .stopped, .waived, .revoked, .done] {
            #expect(LiveAppCard.step(actionState: state, deployStep: nil) == nil, "\(state)")
        }
        #expect(card(Fixtures.started, deployStep: .healthCheck)?.state
            == .working(step: .check, since: Fixtures.start.addingTimeInterval(110), deployStarted: true))
    }

    @Test("the checklist names the four steps in order, with the current one in progress")
    func checklist() throws {
        let rows = try #require(card(Fixtures.approved)?.steps)
        #expect(rows.map(\.name) == ["Build on this Mac", "Upload to Leverage", "Start the database", "Check it answers"])
        #expect(rows.map(\.progress) == [.done, .current, .notYet, .notYet])
        #expect(rows.map(\.accessibilityLabel) == [
            "Build on this Mac, done", "Upload to Leverage, in progress", "Start the database, not started yet",
            "Check it answers, not started yet",
        ])
        #expect(card(Fixtures.approved)?.headline == "Uploading to Leverage…")
        #expect(card(Fixtures.building)?.headline == "Building on this Mac…")
        #expect(card(Fixtures.started, deployStep: .database)?.headline == "Starting the database…")
        #expect(card(Fixtures.started, deployStep: .healthCheck)?.headline == "Checking it answers…")
        #expect(card(Fixtures.done)?.steps.isEmpty == true)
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
        let live = try #require(card(Fixtures.done))
        #expect(live.elapsed(now: Fixtures.start.addingTimeInterval(800)) == nil)
    }

    // MARK: the words

    @Test("build not possible says what to start (HA-16)")
    func buildWords() {
        let words = BuildUnavailableCause.allCases.map {
            card(Fixtures.buildUnavailable($0))?.headline ?? ""
        }
        #expect(words == [
            "Open Docker to build this app.",
            "Install Docker Desktop, then open it, to build this app.",
            "Open Leverage on this Mac to build this app.",
        ])
        #expect(card(Fixtures.page(Fixtures.action(.awaitingBuild), holds: [Fixtures.hold(.buildUnavailable)]))?.headline
            == "This app can't be built on this Mac right now.")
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
        #expect(words == [
            "Couldn't upload it to Leverage: the upload didn't finish.",
            "Couldn't put it online: the app didn't answer its health check within 2 minutes.",
            "Couldn't put it online: Leverage's hosting couldn't be reached.",
            "Couldn't put it online: the confirmation from Leverage's hosting didn't check out.",
            "Couldn't upload it to Leverage: Leverage stopped on this Mac before it finished.",
        ])
    }

    @Test("a failure before the start names the step and the reason in plain words")
    func stopWords() {
        let words = DeployStopCause.allCases.map { LiveAppWords.failure(step: LiveAppCard.step(for: $0), reason: .cause($0)) }
        #expect(words == [
            "Couldn't build it on this Mac: the app's manifest is missing or not valid.",
            "Couldn't build it on this Mac: the build stopped with an error.",
            "Couldn't build it on this Mac: the work changed after its review, so it wasn't built.",
            "Couldn't upload it to Leverage: Leverage's hosting turned the upload down.",
        ])
        #expect(card(Fixtures.stopped())?.headline == "Couldn't build it on this Mac: it stopped before it went online.")
        #expect(card(Fixtures.stopped(byOwner: true, imageRecorded: true))?.headline
            == "Couldn't upload it to Leverage: you stopped it before it went online.")
    }

    @Test("the live states say who can open the app, and a full database says so (HA-12)")
    func liveWords() {
        #expect(card(Fixtures.done, app: Fixtures.app())?.headline == "Online. Only you can open it.")
        #expect(card(Fixtures.done, app: Fixtures.app(shared: true))?.headline
            == "Online. Anyone with the link can open it.")
        #expect(card(Fixtures.done, app: Fixtures.app(databaseFull: true))?.headline == "The app's database is full.")
        #expect(card(Fixtures.done)?.headline == "The app is online.")
        #expect(card(Fixtures.done, app: Fixtures.app(.removed))?.headline
            == "No app left. The app, its database and its images were taken down.")
        #expect(card(Fixtures.waived)?.headline == "No app left. Deploy a live app was waived.")
        #expect(card(Fixtures.waitingForReview)?.headline
            == "It goes online after the work passes its review and you approve the deploy.")
        #expect(card(Fixtures.waitingForApproval)?.headline == "Built on this Mac. It goes online when you approve it.")
    }

    // MARK: the buttons

    @Test("each state offers the choices FR-181 gives it")
    func buttons() {
        let cases: [(TaskPage, HostedApp?, [LiveAppButton])] = [
            (Fixtures.waitingForReview, nil, []),
            (Fixtures.snapshotFailed(.copyFailed), nil, [.tryAgain, .waive]),
            (Fixtures.buildUnavailable(.dockerNotRunning), nil, [.tryAgain, .waive]),
            (Fixtures.building, nil, []),
            (Fixtures.approved, nil, []),
            (Fixtures.started, nil, [.waive]),
            (Fixtures.waitingForApproval, nil, [.approveDeploy, .waive]),
            (Fixtures.deployFailed(.pushFailed), nil, [.tryAgain, .waive]),
            (Fixtures.stopped(), nil, [.returnForRework, .waive]),
            (Fixtures.done, nil, [.removeApp]),
            (Fixtures.done, Fixtures.app(), [.open, .copyLink, .shareOn, .removeApp]),
            (Fixtures.done, Fixtures.app(shared: true), [.open, .copyLink, .shareOff, .removeApp]),
            (Fixtures.done, Fixtures.app(.removed), []),
            (Fixtures.waived, nil, []),
        ]
        for (page, app, expected) in cases {
            #expect(card(page, app: app)?.buttons == expected, "\(String(describing: card(page, app: app)?.state))")
        }
    }

    @Test("Return for rework is offered only when the stopped action's item offers it")
    func reworkOnlyWhenOffered() {
        let page = Fixtures.page(
            Fixtures.action(.stopped), holds: [Fixtures.hold(.actionStopped)],
            items: [Fixtures.item(.stoppedAction, cause: nil, choices: [.waive, .cancel])],
            events: [Fixtures.event(.actionStopped, seq: 9)], started: true)
        #expect(card(page)?.buttons == [.waive])
    }

    @Test("every button has a label in the PRD's words and a VoiceOver label")
    func buttonWords() throws {
        let words = LiveAppButton.allCases.map { LiveAppWords.label($0, shared: false) }
        #expect(words == [
            "Approve deploy", "Waive", "Try again", "Return for rework", "Open", "Copy", "Share", "Share",
            "Remove app",
        ])
        #expect(LiveAppWords.label(.copyLink, shared: true) == "Copy link")
        for button in LiveAppButton.allCases {
            #expect(!LiveAppWords.accessibilityLabel(button, shared: false).isEmpty)
        }
        #expect(LiveAppWords.accessibilityLabel(.copyLink, shared: false) == "Copy the app's address")
        #expect(LiveAppWords.accessibilityLabel(.shareOn, shared: false) == "Share: off. Turn on to let anyone with the link open the app")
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
            $0.waiveAction = ok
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
        let cases: [(TaskPage, LiveAppButton, ContractOperation, String, JSONValue?)] = [
            (Fixtures.snapshotFailed(.copyFailed), .tryAgain, .retrySnapshot, task, nil),
            (Fixtures.snapshotFailed(.copyFailed), .waive, .waiveAction, action, nil),
            (Fixtures.buildUnavailable(.dockerNotRunning), .tryAgain, .retryBuild, action, nil),
            (Fixtures.deployFailed(.pushFailed), .tryAgain, .retryDeploy, action, nil),
            (Fixtures.started, .waive, .waiveAction, action, nil),
            (Fixtures.waitingForApproval, .approveDeploy, .approveAction, action, nil),
            (Fixtures.stopped(), .returnForRework, .returnForRework, task, .object(["criterion_ids": .array([])])),
        ]
        for (page, button, operation, id, body) in cases {
            let (model, owner, _, _, _) = await loaded(page)
            await model.perform(button)
            let call = try #require(owner.calls.last, "\(button)")
            #expect(call.operation == operation, "\(button)")
            #expect(call.path == ["id": id], "\(button)")
            if let body { #expect(call.body == body, "\(button)") }
            #expect(model.failure == nil)
        }
    }

    @Test("Share on and Share off send Set app share with the new value (FR-187)")
    func share() async throws {
        let (privateModel, owner, _, _, _) = await loaded(Fixtures.done, app: .success(Fixtures.app()))
        await privateModel.perform(.shareOn)
        let on = try #require(owner.calls.last)
        #expect(on.operation == .setAppShare)
        #expect(on.path == ["id": Fixtures.actionID.contractString])
        #expect(on.body == .object(["shared": .bool(true)]))

        let (sharedModel, sharedOwner, _, _, _) = await loaded(Fixtures.done, app: .success(Fixtures.app(shared: true)))
        await sharedModel.perform(.shareOff)
        #expect(sharedOwner.calls.last?.body == .object(["shared": .bool(false)]))
    }

    @Test("Remove app asks first and sends nothing; once confirmed it sends Remove app")
    func removeApp() async throws {
        let (model, owner, _, _, _) = await loaded(Fixtures.done, app: .success(Fixtures.app()))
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
        #expect(LiveAppCopy.removeQuestion.text == "Remove this app?")
        #expect(LiveAppCopy.removeExplanation.text
            == "The app, its database and its images are taken down. This can't be undone.")
    }

    @Test("Open and Copy use the address the hosting service gives, and send no command")
    func openAndCopy() async {
        let (model, owner, _, copied, opened) = await loaded(Fixtures.done, app: .success(Fixtures.app()))
        await model.perform(.open)
        await model.perform(.copyLink)
        #expect(opened.value == [URL(string: Fixtures.address)!])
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

    @Test("a refused command says why on the card and keeps the card as it was")
    func refused() async {
        let (model, owner, _, _, _) = await loaded(Fixtures.waitingForApproval)
        owner.script {
            $0.approveAction = { _, _ in throw TransportError(code: .notFound, message: "made up") }
        }
        await model.perform(.approveDeploy)
        #expect(model.failure == ShellCopy.transport(.notFound))
        #expect(model.card?.state == .waitingForApproval(digest: Fixtures.digest))
        #expect(!model.isBusy)
    }

    // MARK: the hosted app

    @Test("the hosted app is read with the task's workspace once the deploy can have made one")
    func readsTheApp() async {
        let (_, _, hosting, _, _) = await loaded(Fixtures.done, app: .success(Fixtures.app()))
        #expect(hosting?.reads.value.map(\.0) == [Fixtures.workspaceID])
        #expect(hosting?.reads.value.map(\.1) == [Fixtures.taskID])
        let (_, _, early, _, _) = await loaded(Fixtures.building, app: .success(Fixtures.app()))
        #expect(early?.reads.value.isEmpty == true)
    }

    @Test("with no hosted session the live card still shows, with no address, and the other states are unchanged")
    func noHosting() async {
        let (model, _, _, _, _) = await loaded(Fixtures.done)
        #expect(model.card?.state == .live(LiveAppDetails(address: nil, shared: nil, databaseFull: false)))
        #expect(model.card?.buttons == [.removeApp])
        let (signedOut, _, _, _, _) = await loaded(Fixtures.done, app: .failure(.notSignedIn))
        #expect(signedOut.card?.state == .live(LiveAppDetails(address: nil, shared: nil, databaseFull: false)))
    }

    @Test("a read that cannot reach the hosting service keeps what was known and invents no state")
    func unreachable() async {
        let (model, _, hosting, _, _) = await loaded(Fixtures.done, app: .success(Fixtures.app(shared: true)))
        #expect(model.card?.state == .live(LiveAppDetails(
            address: URL(string: Fixtures.address), shared: true, databaseFull: false)))
        hosting?.answer.value = .failure(.unreachable)
        await model.update(page: Fixtures.done)
        #expect(model.card?.state == .live(LiveAppDetails(
            address: URL(string: Fixtures.address), shared: true, databaseFull: false)))
        hosting?.answer.value = .failure(.refused(status: 404, code: "not_found"))
        await model.update(page: Fixtures.done)
        #expect(model.card?.state == .live(LiveAppDetails(address: nil, shared: nil, databaseFull: false)))
    }

    @Test("the task page builds the card from its read and reads the hosted app")
    func onTaskPage() async {
        let owner = FakeOwnerAPI()
        owner.script { $0.task = { _ in Fixtures.done } }
        let hosting = FakeHosting(.success(Fixtures.app(shared: true)))
        let model = TaskPageModel(taskID: Fixtures.taskID, api: owner, noteRead: { _ in }, hosting: hosting)
        await model.load()
        #expect(model.liveApp.card?.state == .live(LiveAppDetails(
            address: URL(string: Fixtures.address), shared: true, databaseFull: false)))
        let plain = TaskPageModel(taskID: Fixtures.taskID, api: FakeOwnerAPI(), noteRead: { _ in })
        #expect(plain.liveApp.card == nil)
    }
}
