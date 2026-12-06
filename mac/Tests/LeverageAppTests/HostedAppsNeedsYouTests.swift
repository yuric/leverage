import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

private typealias Fixtures = NeedsYouFixtures

/// The three Needs you items of Hosted apps (FR-173, FR-175, FR-180) and the
/// approval of Deploy a live app (FR-176).
@MainActor
@Suite("Needs you: Hosted apps")
struct HostedAppsNeedsYouTests {
    private static let actionID = UUID(uuidString: "e1e1e1e1-1111-4111-8111-e1e1e1e1e1e1")!

    private func item(_ kind: NeedsYouItem, cause: String?, seq: Int = 5) -> InboxItem {
        var facts: [String: JSONValue] = ["action_id": .string(Self.actionID.contractString)]
        if let cause { facts["cause"] = .string(cause) }
        return Fixtures.item(kind, seq: seq, choices: [.tryAgain, .waive], facts: facts)
    }

    private func loaded(_ items: [InboxItem]) async -> (NeedsYouModel, FakeOwnerAPI) {
        let owner = Fixtures.owner(open: Locked(items))
        let ok: @Sendable (UUID, IdempotencyKey) async throws -> PlainOutcome = { _, key in
            TaskScreenFixtures.plain(.waiveAction, key: key)
        }
        owner.script {
            $0.retrySnapshot = ok
            $0.retryBuild = ok
            $0.retryDeploy = ok
            $0.waiveAction = ok
        }
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in }, timing: .quick)
        await model.load()
        return (model, owner)
    }

    @Test("Work snapshot failed: the PRD's name, why, Try again and Waive")
    func snapshotFailed() async throws {
        let (model, _) = await loaded([item(.snapshotFailed, cause: "work_reference_not_a_folder")])
        let row = try #require(model.rows.first)
        #expect(row.heading == "Work snapshot failed")
        #expect(row.body == "Fix the totals on the invoice page can't go on yet. Couldn't copy the work for its review: where the work is isn't a folder on this Mac. Try again, or waive Deploy a live app and the review goes on with the work folder.")
        #expect(row.buttons.map(\.label) == ["Try again", "Waive"])
        #expect(row.buttons.map(\.action) == [.tryAgain, .waive(Self.actionID)])
    }

    @Test("Build not possible: says what to start, with Try again and Waive")
    func buildUnavailable() async throws {
        let (model, _) = await loaded([item(.buildUnavailable, cause: "docker_not_running")])
        let row = try #require(model.rows.first)
        #expect(row.heading == "Build not possible")
        #expect(row.body == "Fix the totals on the invoice page can't go on yet. Open Docker to build this app. It is built as soon as Docker is open.")
        #expect(row.buttons.map(\.label) == ["Try again", "Waive"])
    }

    @Test("A build held for missing bundled image tools tells the owner how to restore them")
    func bundledImageToolsUnavailable() async throws {
        let (model, _) = await loaded([item(.buildUnavailable, cause: "bundled_image_tools_unavailable")])
        let row = try #require(model.rows.first)
        #expect(row.body == "Fix the totals on the invoice page can't go on yet. Reinstall Leverage on this Mac to restore its built-in image tools.")
        #expect(row.buttons.map(\.label) == ["Try again", "Waive"])
    }

    @Test("A saved Docker installation hold keeps its instructions and an unknown cause stays readable")
    func savedBuildCauses() {
        let docker = NeedsYouWords.body(for: item(.buildUnavailable, cause: "docker_not_installed"), names: NeedsYouNames())
        #expect(docker.contains("Install Docker Desktop, then open it, to build this app."))
        let unknown = NeedsYouWords.body(for: item(.buildUnavailable, cause: "unrecognized"), names: NeedsYouNames())
        #expect(unknown.hasSuffix("This app can't be built on this Mac right now."))
    }

    @Test("Build not possible without the containerd image store: names the Docker setting to turn on")
    func buildUnsupported() async throws {
        let (model, _) = await loaded([item(.buildUnavailable, cause: "docker_unsupported")])
        let row = try #require(model.rows.first)
        #expect(row.heading == "Build not possible")
        #expect(row.body == "Fix the totals on the invoice page can't go on yet. Docker needs the containerd image store. Turn it on in Docker Desktop's settings. It is built as soon as that setting is on.")
        #expect(row.buttons.map(\.label) == ["Try again", "Waive"])
    }

    @Test("Deploy failed: the step and the reason, with Try again and Waive")
    func deployFailed() async throws {
        let (model, _) = await loaded([item(.deployFailed, cause: "health_check_failed")])
        let row = try #require(model.rows.first)
        #expect(row.heading == "Deploy failed")
        #expect(row.body == "Fix the totals on the invoice page can't go on yet. Couldn't put it online: the app didn't answer its health check within 2 minutes. Try again puts the same approved build online. Waive takes down only what this deploy made.")
        #expect(row.buttons.map(\.label) == ["Try again", "Waive"])
    }

    @Test("Rework from a versioned Needs you row binds the open item")
    func missingApprovedImage() async throws {
        let page = LiveAppFixtures.missingApprovedImage()
        let item = page.inboxItems[0]
        let (model, owner) = await loaded([item])
        owner.script {
            $0.task = { _ in page }
            $0.submitSolution = { _, key in TaskScreenFixtures.plain(.returnForRework, key: key) }
        }
        let row = try #require(model.rows.first)
        #expect(row.body.contains("approved build is missing or damaged"))
        #expect(!row.body.contains("Try again"))
        #expect(row.buttons.isEmpty)
        #expect(row.solutions.map(\.choice) == [.returnForRework, .other])
        // Versioned rows display numbered solutions. An old-style button
        // command cannot bypass the item and revision shown to the owner.
        await model.perform(.returnForRework, on: row.id)
        #expect(owner.calls.allSatisfy { $0.operation != .returnForRework })
        await model.pick(number: 1, on: row)
        #expect(model.solutionCriteria.map(\.id) == [LiveAppFixtures.criterionID])
        model.selectedSolutionCriteria = [LiveAppFixtures.criterionID]
        await model.confirmSolution()
        let call = try #require(owner.calls.last { $0.operation == .returnForRework })
        #expect(call.path == ["id": LiveAppFixtures.taskID.contractString])
        #expect(call.body?["criterion_ids"] == .array([.string(LiveAppFixtures.criterionID.contractString)]))
        #expect(call.body?["binding"]?["item_id"] == .string(item.id.contractString))
        #expect(call.body?["binding"]?["revision"] == .number(1))
    }

    @Test("the server's timer names no helper running: what to open, and that Leverage stopped")
    func noHelperRunning() async throws {
        let build = NeedsYouWords.body(for: item(.buildUnavailable, cause: "no_helper_running"), names: NeedsYouNames())
        #expect(build == "A task can't go on yet. Open Leverage on this Mac to build this app. It is built as soon as Leverage is open.")
        let deploy = NeedsYouWords.body(for: item(.deployFailed, cause: "no_helper_running"), names: NeedsYouNames())
        #expect(deploy == "A task can't go on yet. Couldn't upload it to Leverage: Leverage stopped on this Mac before it finished. Try again puts the same approved build online. Waive takes down only what this deploy made.")
    }

    @Test("each cause of the three items reads as a plain sentence with no code in it")
    func everyCause() async {
        let causes: [(NeedsYouItem, [String])] = [
            (.snapshotFailed, SnapshotFailureCause.allCases.map(\.rawValue)),
            (.buildUnavailable, BuildUnavailableCause.allCases.map(\.rawValue)),
            (.deployFailed, DeployFailureCause.allCases.map(\.rawValue)),
        ]
        for (kind, list) in causes {
            for cause in list + ["something_new"] {
                let body = NeedsYouWords.body(for: item(kind, cause: cause), names: NeedsYouNames())
                #expect(!body.contains("_"), "\(kind) \(cause): \(body)")
                #expect(BannedTerms.found(in: body).isEmpty, "\(body)")
            }
        }
    }

    @Test("Try again sends the retry of its own item; Waive waives the Deploy a live app")
    func commands() async throws {
        let cases: [(NeedsYouItem, String, ContractOperation, String)] = [
            (.snapshotFailed, "copy_failed", .retrySnapshot, Fixtures.taskID.contractString),
            (.buildUnavailable, "docker_not_installed", .retryBuild, Self.actionID.contractString),
            (.deployFailed, "push_failed", .retryDeploy, Self.actionID.contractString),
        ]
        for (kind, cause, operation, id) in cases {
            let open = item(kind, cause: cause)
            let (model, owner) = await loaded([open])
            await model.perform(.tryAgain, on: open.id)
            let retry = try #require(Fixtures.calls(owner, operation).first, "\(kind)")
            #expect(retry.path == ["id": id])
            await model.perform(.waive(Self.actionID), on: open.id)
            let waive = try #require(Fixtures.calls(owner, .waiveAction).first, "\(kind)")
            #expect(waive.path == ["id": Self.actionID.contractString])
        }
    }

    @Test("a notification about an item already gone uses the item's name")
    func settledHeadings() {
        #expect(NeedsYouWords.settledHeading(kind: .snapshotFailed) == "Work snapshot failed")
        #expect(NeedsYouWords.settledHeading(kind: .buildUnavailable) == "Build not possible")
        #expect(NeedsYouWords.settledHeading(kind: .deployFailed) == "Deploy failed")
        for kind in [NeedsYouItem.snapshotFailed, .buildUnavailable, .deployFailed] {
            #expect(NeedsYouWords.isShown(kind))
        }
    }

    @Test("Live app change failed says which change, and Open task opens the task (FR-187)")
    func appChangeFailed() async throws {
        let cases: [(String, String)] = [
            ("share_on", "Leverage couldn't share the app of “Fix the totals on the invoice page”."),
            ("share_off", "Leverage couldn't make the app of “Fix the totals on the invoice page” private."),
            ("rename", "Leverage couldn't rename the app of “Fix the totals on the invoice page”."),
            ("remove", "Leverage couldn't remove the app of “Fix the totals on the invoice page”. It is still online."),
        ]
        for (change, said) in cases {
            let item = Fixtures.appChangeFailed(seq: 5, change: change)
            let owner = Fixtures.owner(open: Locked([item]))
            let opened = Locked<[UUID]>([])
            let model = NeedsYouModel(
                api: owner, noteRead: { _ in }, openTask: { task, editing in
                    #expect(!editing)
                    opened.update { $0.append(task) }
                }, timing: .quick)
            await model.load()
            let row = try #require(model.rows.first, "\(change)")
            #expect(row.heading == "Couldn't change the live app")
            #expect(row.body == said + " Open the task to try again.")
            #expect(row.buttons.map(\.label) == ["Open task"])
            #expect(row.buttons.map(\.action) == [.openTask])
            #expect(BannedTerms.found(in: row.heading + " " + row.body).isEmpty)
            await model.perform(.openTask, on: row.id)
            #expect(opened.value == [Fixtures.taskID])
            #expect(owner.calls.allSatisfy { $0.operation != .removeApp && $0.operation != .setAppShare })
        }
        let unknown = NeedsYouWords.body(
            for: Fixtures.appChangeFailed(seq: 5, change: "something_new"), names: NeedsYouNames())
        #expect(unknown == "Open the task to try again.")
        #expect(NeedsYouWords.isShown(.appChangeFailed))
        #expect(NeedsYouWords.settledHeading(kind: .appChangeFailed) == "Couldn't change the live app")
        #expect(AnalyticsCopy.item(.appChangeFailed).text == "Live app changes that failed")
    }

    @Test("a failed teardown offers Try again, which asks for Remove app again and leaves the item open")
    func appChangeFailedTryAgain() async throws {
        let item = Fixtures.appChangeFailed(seq: 5, change: "remove", tryAgain: true)
        let owner = Fixtures.owner(open: Locked([item]))
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in }, timing: .quick)
        await model.load()
        let row = try #require(model.rows.first)
        let said = "Leverage couldn't remove the app of “Fix the totals on the invoice page”. It is still online."
        #expect(row.body == said + " Try again, or open the task.")
        #expect(!row.body.contains("Open the task to try again"))
        #expect(row.buttons.map(\.label) == ["Try again", "Open task"])
        #expect(row.buttons.map(\.action) == [.tryAgain, .openTask])
        #expect(BannedTerms.found(in: row.heading + " " + row.body).isEmpty)
        await model.perform(.tryAgain, on: row.id)
        let sent = Fixtures.calls(owner, .removeApp)
        #expect(sent.count == 1)
        #expect(sent.first?.path == ["id": Fixtures.liveAppActionID.contractString])
        #expect(owner.calls.allSatisfy { $0.operation != .setAppShare })
        // Try again does not close the item: the server does, when the helper reports the teardown done.
        #expect(model.rows.map(\.id) == [row.id])
        // Without the choice there is no Try again.
        let share = Fixtures.appChangeFailed(seq: 6, change: "share_on")
        #expect(NeedsYouWords.buttons(for: share, names: NeedsYouNames()).map(\.action) == [.openTask])
    }

    @Test("the approval of Deploy a live app shows the image digest and offers Approve deploy (FR-176)")
    func deployApproval() async throws {
        let digest = LiveAppFixtures.digest
        let action = OutwardAction(
            id: Self.actionID, taskID: Fixtures.taskID, kind: .deploy, description: "Deploy a live app",
            state: .requested)
        let page = TaskPage(
            task: TaskSummary(id: Fixtures.taskID, title: Fixtures.taskTitle, state: .finishing),
            actions: [action],
            events: [TaskScreenFixtures.event(
                .actionImageRecorded, seq: 4, taskID: Fixtures.taskID, actorKind: .app, subjectKind: .action,
                subjectID: Self.actionID, payload: ["image_digest": .string(digest)])],
            reviewerSeatExists: true, asOfSeq: 9)
        let approval = Fixtures.item(
            .approval, seq: 6, facts: ["action_id": .string(Self.actionID.contractString)])
        let owner = Fixtures.owner(open: Locked([approval]))
        owner.script { $0.task = { _ in page } }
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in }, timing: .quick)
        await model.load()
        let row = try #require(model.rows.first)
        #expect(row.heading == "Deploy a live app?")
        #expect(row.body == "Fix the totals on the invoice page passed its review and was built on this Mac. Approve deploy puts this build online: \(digest).")
        #expect(row.buttons.map(\.label) == ["Approve deploy", "Do not deploy"])
    }
}
