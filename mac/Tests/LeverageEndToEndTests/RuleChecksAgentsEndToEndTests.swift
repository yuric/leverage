import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

// The Rule checks milestone's acceptance run, part two (milestone 4 plan
// §5.2): the orchestrator offline and back, the provider rule at review, and
// a contract a planner drafts. Run as RuleChecksEndToEndTests.swift says.

/// The orchestrator's seat and its last-polled time, from `list_seats`.
private func lastPolled(_ world: RuleChecksWorld, _ seat: UUID) async throws -> Date? {
    try await world.owner.seats().seats.first { $0.id == seat }?.lastPolledAt
}

@Suite("The orchestrator offline", .serialized, .enabled(if: ruleChecksEnabled))
struct OrchestratorOfflineEndToEndTests {
    /// L909: stopping the orchestrator the app runs opens one workspace item
    /// within 120 seconds of its last poll; starting it again queues the
    /// waiting checks without a click. The bound is read from the server's
    /// own times, so a slow machine cannot fail it; the wait for the item is
    /// longer only so that one can see it.
    @Test("a stopped orchestrator opens one workspace item, and starting it again lets the check through")
    func testOfflineAndBack() async throws {
        try await withRuleChecksWorld("orchestrator-offline") { world in
            let studio = try await world.addLogin(.gemini, name: "Studio")
            let orchestrator = try await world.owner.connect("Orchestrator", role: .orchestrator, login: studio)
            try await world.owner.waitUntilRunning([orchestrator])
            try await eventually("the orchestrator polled", deadline: ruleCheckDeadline) {
                try await lastPolled(world, orchestrator) != nil
            }
            let details = try await world.shippedRule("specific_details").rule.id

            try await world.owner.stopAndWait(seat: orchestrator)
            let added = try await world.addTask(title: "Offline \(world.markers[0])")
            #expect(added.contract.outcome == .pending)
            let task = added.task

            let opened = try await world.waitFor("inbox.opened (orchestrator_offline)", deadline: 150) {
                $0.type == .inboxOpened && $0.string("kind") == "orchestrator_offline"
            }
            let polled = try #require(try await lastPolled(world, orchestrator), "the seat's last poll is kept")
            let seconds = opened.at.timeIntervalSince(polled)
            #expect(seconds <= 120, "the item opened \(seconds) s after the last poll (L909)")
            #expect(seconds >= 90, "and not before L401's 90 seconds: \(seconds) s")
            #expect(opened.taskID == nil, "it is about the workspace")

            let open = try await world.owner.listInbox(afterSeq: nil, wait: nil).items.filter { $0.state == .open }
            let offline = open.filter { $0.kind == .orchestratorOffline }
            let item = try #require(offline.first)
            #expect(offline.count == 1 && item.aboutKind == .workspace)
            #expect(item.waitingChecks == 1, "the item counts one waiting check")
            #expect(!open.contains { $0.aboutID == task }, "no item about the task")
            var events = await world.follower.events(of: task)
            #expect(!events.contains { $0.type == .inboxOpened })

            // Started again, and nothing else is sent.
            _ = try await world.owner.startSeat(seatID: orchestrator, key: IdempotencyKey()).completedResult()
            let resolved = try await world.waitFor("inbox.resolved", deadline: ruleCheckDeadline) {
                $0.type == .inboxResolved && $0.subjectID == item.id
            }
            _ = try await world.waitFor("task.ready", task: task) { $0.taskID == task && $0.type == .taskReady }
            events = await world.follower.events(of: task)
            try inOrder(events, [
                .type(.jobClaimed) { $0.actorID == orchestrator },
                Expected("check.finished (passed)") { $0.isCheck(.checkFinished, rule: details, result: "passed") },
                .type(.taskReady) { $0.commandID == added.contractKey.value },
            ])
            // Claimed only once the seat ran again. The sweep's timer may
            // resolve the item before or after that first claim: the item
            // closes when the role polls again (L402), not when it claims.
            #expect(events.filter { $0.type == .jobClaimed }.allSatisfy { $0.seq > opened.seq })
            #expect(resolved.seq > opened.seq)
            #expect(await world.wholeLog().filter { $0.type == .inboxOpened && $0.string("kind") == "orchestrator_offline" }.count == 1)

            try checkKeysAndCauses(await world.wholeLog())
            try await world.stopSeats([orchestrator])
        }
    }
}

@Suite("The provider rule", .serialized, .enabled(if: ruleChecksEnabled))
struct ProviderRuleEndToEndTests {
    /// L448, L912: a reviewer of the provider that built the task is never
    /// offered its review, the owner is told nobody may review it, and a
    /// reviewer of another provider takes it to Done.
    @Test("a reviewer of the building provider is never offered the review; one of another provider passes it")
    func testNoReviewerEligibleThenAnother() async throws {
        try await withRuleChecksWorld("provider-rule") { world in
            let one = try await world.addLogin(.claude, name: "One")
            let two = try await world.addLogin(.claude, name: "Two")
            let studio = try await world.addLogin(.gemini, name: "Studio")
            let builder = try await world.owner.connect("Builder", role: .builder, login: one)
            let claudeReviewer = try await world.owner.connect("Claude reviewer", role: .reviewer, login: two)
            let orchestrator = try await world.owner.connect("Orchestrator", role: .orchestrator, login: studio)
            try await world.owner.waitUntilRunning([builder, claudeReviewer, orchestrator])

            let task = try await world.addTask(title: "Provider rule \(world.markers[0])").task
            let submitted = try await world.waitFor("task.submitted", task: task) {
                $0.taskID == task && $0.type == .taskSubmitted
            }
            let opened = try await world.waitFor("inbox.opened (no_reviewer_eligible)", task: task) {
                $0.taskID == task && $0.type == .inboxOpened && $0.string("kind") == "no_reviewer_eligible"
            }
            #expect(opened.commandID == submitted.commandID, "opened at submit")

            // The reviewer declares its capabilities on startup, then polls
            // twice without taking the review.
            var seen: [Date] = []
            try await eventually("the Claude reviewer's last poll moved twice", deadline: ruleCheckDeadline) {
                if let at = try await lastPolled(world, claudeReviewer), seen.last != at { seen.append(at) }
                return seen.count >= 3
            }
            let log = await world.wholeLog()
            #expect(!log.contains { $0.type == .reviewStarted })
            try checkReviewerDeclaration(log, reviewer: claudeReviewer)

            // A reviewer on Codex (the reference runner offers no Gemini
            // reviewer, plan §0.1 fact 27).
            let team = try await world.addLogin(.codex, name: "Team")
            let codexReviewer = try await world.owner.connect("Codex reviewer", role: .reviewer, login: team)
            _ = try await world.waitForDone(task)
            let events = await world.follower.events(of: task)
            try inOrder(events, after: opened.seq, [
                .type(.inboxResolved) { $0.taskID == task },
                .type(.reviewStarted) { $0.actorID == codexReviewer },
                .type(.reviewPassed) { $0.actorID == codexReviewer },
                .type(.taskDone),
            ])
            let started = try #require(events.first { $0.type == .reviewStarted })
            #expect(started.string("credential_id").flatMap(UUID.init(uuidString:)).map { $0 == team } ?? true)
            #expect(!events.contains { $0.actorID == claudeReviewer })

            try checkKeysAndCauses(await world.wholeLog())
            try await world.stopSeats([builder, claudeReviewer, orchestrator, codexReviewer])
        }
    }

    /// Release acceptance: "Reviewer at a limit never continues on a
    /// builder's provider" (L913, HE-41). The Codex reviewer meets a limit
    /// on its first review prompt; the only login after its own is a Claude
    /// one, the builder's provider, so the review is released, Needs you
    /// says nobody may review it, and no review prompt ever runs in that
    /// login's settings folder.
    @Test("a reviewer at a limit never continues on the building provider's login")
    func testReviewerLimitNeverOnBuildersProvider() async throws {
        try await withRuleChecksWorld("reviewer-limit-builders-provider") { world in
            let team = UUID(), two = UUID()
            try world.write(RuleChecksScenario(directives: [
                .reply("codex/run-limit-five-hour.json", tool: "codex", account: world.accountFolder(team),
                       onPrompt: 1, resetInSeconds: 3600, times: 1),
            ]))
            // In this order, so the reviewer's candidates are Team, then Two.
            let studio = try await world.addLogin(.gemini, name: "Studio")
            let one = try await world.addLogin(.claude, name: "One")
            _ = try await world.addLogin(.codex, name: "Team", id: team)
            _ = try await world.addLogin(.claude, name: "Two", id: two)
            let builder = try await world.owner.connect("Builder", role: .builder, login: one)
            let reviewer = try await world.owner.connect("Reviewer", role: .reviewer, login: team)
            let orchestrator = try await world.owner.connect("Orchestrator", role: .orchestrator, login: studio)
            try await world.owner.waitUntilRunning([builder, reviewer, orchestrator])

            let task = try await world.addTask(title: "Reviewer limit \(world.markers[0])").task
            let opened = try await world.waitFor("inbox.opened (no_reviewer_eligible)", task: task) {
                $0.taskID == task && $0.type == .inboxOpened && $0.string("kind") == "no_reviewer_eligible"
            }
            let events = await world.follower.events(of: task)
            let found = try inOrder(events, [
                .type(.taskSubmitted),
                .type(.reviewStarted) { $0.actorID == reviewer },
                .type(.credentialLimitReached) { $0.subjectID == team && $0.id("seat_id") == reviewer },
                .type(.reviewReleased),
                .type(.inboxOpened) { $0.seq == opened.seq },
            ])
            #expect(found[3].commandID == found[2].commandID, "released by the limit report itself")
            #expect(!events.contains { $0.type == .credentialSwitched }, "the review moved to no other login")

            // The reviewer polls twice more and takes nothing.
            var seen: [Date] = []
            try await eventually("the reviewer's last poll moved twice", deadline: ruleCheckDeadline) {
                if let at = try await lastPolled(world, reviewer), seen.last != at { seen.append(at) }
                return seen.count >= 3
            }
            let after = await world.follower.events(of: task)
            #expect(after.filter { $0.type == .reviewStarted }.count == 1, "no review started again")
            #expect(!after.contains { $0.type == .credentialSwitched })
            #expect(try await world.owner.task(id: task).task.state == .inReview)
            let open = try await world.owner.listInbox(afterSeq: nil, wait: nil).items.filter {
                $0.state == .open && $0.aboutID == task
            }
            #expect(open.map(\.kind) == [.noReviewerEligible])

            // One review prompt ran, on Team; none in Two's settings folder,
            // and none on Claude at all.
            let reviews = try reviewPrompts(world)
            let teamFolder = resolved(world.accountFolder(team))
            let twoFolder = resolved(world.accountFolder(two))
            #expect(reviews.map(\.tool) == ["codex"], "review prompts: \(reviews)")
            #expect(reviews.allSatisfy { $0.folder == teamFolder }, "only on Team: \(reviews)")
            #expect(!reviews.contains { $0.folder == twoFolder }, "never in Two's folder: \(reviews)")

            try checkKeysAndCauses(await world.wholeLog())
            try await world.stopSeats([builder, reviewer, orchestrator])
        }
    }

    /// The same limit with a Grok login after the Claude one: the review
    /// passes over the builder's provider and goes on on Grok to Done.
    @Test("a reviewer at a limit passes over the building provider and continues on a third provider")
    func testReviewerLimitContinuesOnThirdProvider() async throws {
        try await withRuleChecksWorld("reviewer-limit-third-provider") { world in
            let team = UUID(), two = UUID(), grok = UUID()
            try world.write(RuleChecksScenario(directives: [
                .reply("codex/run-limit-five-hour.json", tool: "codex", account: world.accountFolder(team),
                       onPrompt: 1, resetInSeconds: 3600, times: 1),
            ]))
            // The reviewer's candidates are Team, Two, then Grok.
            let studio = try await world.addLogin(.gemini, name: "Studio")
            let one = try await world.addLogin(.claude, name: "One")
            _ = try await world.addLogin(.codex, name: "Team", id: team)
            _ = try await world.addLogin(.claude, name: "Two", id: two)
            _ = try await world.addLogin(.grok, name: "Grok", id: grok)
            let builder = try await world.owner.connect("Builder", role: .builder, login: one)
            let reviewer = try await world.owner.connect("Reviewer", role: .reviewer, login: team)
            let orchestrator = try await world.owner.connect("Orchestrator", role: .orchestrator, login: studio)
            try await world.owner.waitUntilRunning([builder, reviewer, orchestrator])

            let task = try await world.addTask(title: "Reviewer limit \(world.markers[0])").task
            _ = try await world.waitForDone(task)
            let events = await world.follower.events(of: task)
            let found = try inOrder(events, [
                .type(.taskSubmitted),
                .type(.reviewStarted) { $0.actorID == reviewer },
                .type(.credentialLimitReached) { $0.subjectID == team && $0.id("seat_id") == reviewer },
                .type(.credentialSwitched) {
                    $0.subjectID == grok && $0.id("from_credential_id") == team && $0.id("seat_id") == reviewer
                },
                .type(.reviewPassed) { $0.actorID == reviewer },
                .type(.taskDone),
            ])
            #expect(found[3].commandID == found[2].commandID, "switched by the limit report itself")
            #expect(!events.contains { $0.type == .reviewReleased })
            #expect(!events.contains { $0.type == .credentialSwitched && $0.subjectID == two })
            #expect(!events.contains { $0.type == .inboxOpened && $0.string("kind") == "no_reviewer_eligible" })

            // The review prompts ran on Team, then on Grok; none on Claude.
            let reviews = try reviewPrompts(world)
            #expect(reviews.map(\.tool) == ["codex", "grok"], "review prompts: \(reviews)")
            #expect(reviews.first?.folder == resolved(world.accountFolder(team)))
            #expect(!reviews.contains { $0.folder == resolved(world.accountFolder(two)) })

            try checkKeysAndCauses(await world.wholeLog())
            try await world.stopSeats([builder, reviewer, orchestrator])
        }
    }

    /// Every review prompt the stand-ins answered, in order: its tool and
    /// the settings folder its run named (nil for a tool with one sign-in).
    private func reviewPrompts(_ world: RuleChecksWorld) throws -> [(tool: String, folder: String?)] {
        try world.tools.calls().filter { call in
            call.argv.contains { $0.contains("LEVERAGE-CRITERION") }
        }.map { call in
            let folder = call.env["CLAUDE_CONFIG_DIR"] ?? call.env["CODEX_HOME"]
            return (call.tool, folder.map { resolved(URL(fileURLWithPath: $0)) })
        }
    }

    private func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    private func checkReviewerDeclaration(_ log: [EventRecord], reviewer: UUID) throws {
        let reviewerEvents = log.filter { $0.actorID == reviewer }
        #expect(reviewerEvents.map(\.type) == [.seatCapabilitiesDeclared])
        let declaration = try #require(reviewerEvents.first)
        #expect(declaration.subjectID == reviewer && declaration.taskID == nil)
        // A reviewer on Claude Code takes mentions under best-effort isolation
        // (FR-131, ADR 0033), not recommendations.
        #expect(declaration.payload["capabilities"] == .array([.string("mention")]))
    }
}

@Suite("A drafted contract", .serialized, .enabled(if: ruleChecksEnabled))
struct DraftContractEndToEndTests {
    /// L802: Draft the details. A planner writes the contract, the shipped
    /// rules check it, and the task is Ready, its work reference kept.
    @Test("a planner drafts the contract, the checks pass, and the task is Ready")
    func testDraftToReady() async throws {
        try await withRuleChecksWorld("draft-contract") { world in
            let team = try await world.addLogin(.codex, name: "Team")
            let studio = try await world.addLogin(.gemini, name: "Studio")
            let planner = try await world.owner.connect("Planner", role: .planner, login: team)
            let orchestrator = try await world.owner.connect("Orchestrator", role: .orchestrator, login: studio)
            try await world.owner.waitUntilRunning([planner, orchestrator])
            let criteria = try await world.shippedRule("acceptance_criteria").rule.id
            let details = try await world.shippedRule("specific_details").rule.id

            let addKey = IdempotencyKey()
            let added = try await world.owner.addTask(
                AddTaskRequest(
                    title: "Draft \(world.markers[0])", details: "A page names \(world.markers[1]).",
                    priority: .normal, workReference: world.work.path, state: .backlog),
                key: addKey)
            let task = try #require(try added.completedResult()?.taskID)
            let draftKey = IdempotencyKey()
            _ = try await world.owner.draftContract(taskID: task, key: draftKey).completedResult()
            _ = try await world.waitFor("task.ready", task: task) { $0.taskID == task && $0.type == .taskReady }

            let events = await world.follower.events(of: task)
            let found = try inOrder(events, [
                .type(.jobQueued) { $0.commandID == draftKey.value && $0.string("kind") == "contract_draft" },
                .type(.jobClaimed) { $0.actorID == planner },
                .type(.jobFinished) { $0.actorID == planner },
                .type(.costReported) { $0.actorID == planner },
                Expected("check.finished (acceptance criteria, passed)") {
                    $0.isCheck(.checkFinished, rule: criteria, result: "passed") && $0.actorID == planner
                },
                Expected("check.queued with the planner as requester") {
                    $0.isCheck(.checkQueued, rule: details) && $0.actorID == planner
                },
                .type(.jobClaimed) { $0.actorID == orchestrator },
                Expected("check.finished (specific details, passed)") {
                    $0.isCheck(.checkFinished, rule: details, result: "passed") && $0.actorID == orchestrator
                },
                .type(.taskContractChanged),
                .type(.taskReady),
            ])
            #expect(found[8].commandID == found[5].commandID, "Complete contract under the planner's result's key")

            let page = try await world.owner.task(id: task)
            #expect(page.task.workReference == world.work.path, "the work reference the test gave")
            #expect(page.task.details == "A page names \(world.markers[1]).\n\nWritten by the stand-in planner.")
            #expect(page.task.state == .ready)
            #expect(page.steps.map(\.kind) == [.waitContract, .draft, .check, .waitReady])

            try checkKeysAndCauses(await world.wholeLog())
            try await world.stopSeats([planner, orchestrator])
        }
    }
}
