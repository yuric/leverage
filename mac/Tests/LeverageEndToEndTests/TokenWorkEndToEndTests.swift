import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

// An API token carries out work (FR-065, FR-069, FR-071, FR-077, FR-082;
// ADR 0024): the cases that switch the token providers on. Each runs alone
// on a database of its own, which scripts/e2e_tokens.sh starts with
// `LEVERAGE_E2E=tokens`, with the real helper and runner, the stand-in
// opencode (mac/Tests/StandIns/provider_tool.py) and the stand-in provider
// API (provider_api.py). No case reaches a real provider. Every case that
// runs work on a token ends with `checkTokenKept`, which is FR-069's
// acceptance line: the token in no argument, not in the runner's
// environment, in no file and no log line, and in no child environment but
// opencode's key variable; no run folder left after the run or the next
// helper start. The script's secret scan is the rest of it.

let tokensEnabled = ProcessInfo.processInfo.environment[EnvironmentKeys.e2e] == "tokens"

private let criteria = ["criterion-1.txt exists.", "criterion-2.txt exists."]
private let deadline = CredentialsHarness.deadline

/// A made-up API token of one provider: its marker, which the stand-in
/// provider API knows, and the model and ceiling Add credential sends.
private struct Token {
    let provider: Provider
    let number: Int
    let model: String?
    var ceiling: String = "2.00"

    var marker: String { "LVRG-TOKEN-" + String(format: "%012d", number) }
    var directive: StandInScenario.TokenDirective { .reply("\(provider.rawValue)/usage-ok.json") }
    var rejected: StandInScenario.TokenDirective { .reply("\(provider.rawValue)/usage-signed-out.json") }
}

/// Starts a token case's world with `tokens` known to the provider API,
/// records their markers for the secret scan, runs `body`, and stops it all.
private func withTokenWorld(
    _ name: String, tokens: [Token], _ body: (CredentialsHarness) async throws -> Void
) async throws {
    let world = try await CredentialsHarness.start(
        name: name, tokens: Dictionary(uniqueKeysWithValues: tokens.map { ($0.marker, $0.directive) }))
    try await withCleanup {
        try world.folder.record(secrets: tokens.map(\.marker))
        try (tokens.map(\.marker).joined(separator: "\n") + "\n").write(
            to: world.folder.url.appendingPathComponent("token-markers.txt"), atomically: true, encoding: .utf8)
        try await body(world)
    } cleanup: {
        await world.stop()
    }
}

extension CredentialsHarness {
    /// Add credential for an API token as the app sends it: the token to
    /// the helper over the local channel, then the Add command with its
    /// masked label, model and per-run spend ceiling (FR-077, FR-082).
    fileprivate func add(_ token: Token, name: String, id: UUID = UUID()) async throws -> UUID {
        try await helper.send(.token(credentialID: id, provider: token.provider, token: token.marker))
        let request = AddCredentialRequest(
            credentialID: id, kind: .apiToken, provider: token.provider, name: name,
            maskedLabel: MaskedLabel.forToken(token.marker), model: token.model, strengthRank: 1,
            runSpendCeiling: token.ceiling)
        guard let added = try await owner.addCredential(request, key: IdempotencyKey()).completedResult() else {
            throw EndToEndFailure("add_credential answered no request for \(name)")
        }
        let check = try await finishedRequest(added.helperRequestID, owner: owner, deadline: Self.deadline)
        guard check.state == .finished else {
            throw EndToEndFailure("the token check of \(name) did not pass: \(String(describing: check.result))")
        }
        _ = try await follower.wait(for: "\(name) added", deadline: Self.deadline) {
            $0.type == .credentialAdded && $0.subjectID == id
        }
        return id
    }

    /// The opencode runs so far that were work, oldest first.
    fileprivate func opencodeRuns() throws -> [StandInCall] {
        try tools.calls().filter { $0.tool == "opencode" && $0.argv.first == "run" }
    }
}

private func wholeLog(_ world: CredentialsHarness) async -> [EventRecord] {
    await world.follower.seen.sorted { $0.seq < $1.seq }
}

private func firstPassed(_ events: [EventRecord], task: UUID) throws -> EventRecord {
    try #require(events.first { $0.taskID == task && $0.type == .criterionPassed }, "criterion 1 passed")
}

@Suite("API tokens carry out work", .serialized, .enabled(if: tokensEnabled),
       .timeLimit(.minutes(Patience.minutes(8))))
struct TokenWorkEndToEndTests {
    /// FR-065, ADR 0024 item 13: a 401 during a token's run opens "Token
    /// stopped working" with Verify and Remove, never Sign in again. A
    /// Verify while the provider still refuses the token keeps the hold;
    /// once the token works again, Verify closes it and the same token
    /// goes on to Done.
    @Test("a token that stops working is held with Verify and Remove, and Verify closes the hold")
    func testStoppedTokenVerified() async throws {
        let token = Token(provider: .claudeApi, number: 1, model: "claude-sonnet-5-5")
        try await withTokenWorld("token-stopped", tokens: [token]) { world in
            try world.tools.write(scenario: StandInScenario(reviews: [.init()], directives: [
                .reply("opencode/claude_api/run-signed-out.json", tool: "opencode", account: nil, onPrompt: 2),
            ]))
            let reviewerLogin = try await world.owner.addLogin(.codex, name: "Reviewer", deadline: deadline)
            let tokenID = try await world.add(token, name: "Claude API")
            let builder = try await world.owner.connect("Builder", role: .builder, login: tokenID)
            let reviewer = try await world.owner.connect("Reviewer", role: .reviewer, login: reviewerLogin)
            try await world.owner.waitUntilRunning([builder, reviewer])

            let task = try await world.owner.addReadyTask(
                title: "A token stops working", criteria: criteria, folder: world.work).task
            let held = try await world.follower.wait(
                for: "the credential_signed_out hold", deadline: 180,
                failing: { $0.taskID == task && $0.type == .taskCancelled },
                where: { $0.taskID == task && $0.type == .holdOpened })
            #expect(held.string("reason") == HoldReason.credentialSignedOut.rawValue)
            #expect(held.id("credential_id") == tokenID)

            let opened = try await world.follower.wait(for: "the Token stopped working item", deadline: deadline) {
                $0.type == .inboxOpened && $0.taskID == task
            }
            let items = try await world.owner.listInbox(afterSeq: nil, wait: nil).items
                .filter { $0.state == .open && $0.aboutID == task }
            let item = try #require(items.count == 1 ? items.first : nil, "one open item about the task: \(items)")
            #expect(item.id == opened.subjectID)
            #expect(item.kind == .tokenStopped)
            #expect(item.credentialID == tokenID)
            #expect(item.choices == [.verify, .remove, .other], "Verify, Remove and Other on an API token")
            #expect(!world.tools.isSignedIn("claude"), "no provider tool's sign-in was opened")

            // Verify while the provider still refuses the token: the hold stays.
            try world.providerAPI.update(tokens: [token.marker: token.rejected])
            _ = try await world.owner.followed(
                "Verify the refused token",
                world.owner.verifyCredential(credentialID: tokenID, key: IdempotencyKey()),
                expected: .failed, deadline: deadline)
            let stillHeld = try await world.owner.task(id: task).holds.contains {
                $0.id == held.subjectID && $0.closedAt == nil
            }
            #expect(stillHeld, "a Verify that fails keeps the hold")

            // The token is fixed at the provider; Verify closes the hold.
            try world.providerAPI.update(tokens: [token.marker: token.directive])
            let verifyKey = IdempotencyKey()
            _ = try await world.owner.followed(
                "Verify the fixed token",
                world.owner.verifyCredential(credentialID: tokenID, key: verifyKey), deadline: deadline)
            _ = try await world.follower.wait(for: "the hold closed", deadline: deadline) {
                $0.type == .holdClosed && $0.subjectID == held.subjectID
            }
            _ = try await world.handoffWorld.waitForDone(task)

            let log = await wholeLog(world)
            try inOrder(log, after: try firstPassed(log, task: task).seq, [
                .type(.credentialSignedOut) { $0.subjectID == tokenID && $0.id("seat_id") == builder },
                .type(.holdOpened) { $0.taskID == task && $0.string("reason") == "credential_signed_out" },
                .type(.inboxOpened) { $0.taskID == task },
                .type(.credentialVerified) { $0.subjectID == tokenID },
                .type(.holdClosed) { $0.taskID == task },
                .type(.criterionStarted) { $0.taskID == task },
                .type(.criterionPassed) { $0.taskID == task },
                .type(.taskSubmitted) { $0.taskID == task },
                .type(.reviewPassed) { $0.taskID == task },
                .type(.taskDone) { $0.taskID == task },
            ])
            #expect(!log.contains { $0.type == .credentialSwitched }, "the same token went on")
            #expect(log.contains { $0.type == .inboxResolved && $0.subjectID == item.id }, "the item closed")
            try await checkHandoff(world.handoffWorld, task: task, builder: builder, recoveries: [.waited])
            try await stopTokenSeats(world, [builder, reviewer])
            try await checkTokenKept(world, tokens: [token], runs: 3)
        }
    }

    /// FR-074, ADR 0024 item 13: opencode fails with a bare 403, which no
    /// rule names, so the runner asks whether the token still works. The
    /// helper hands the runner the loopback provider address it was given,
    /// so that sign-in probe reaches the stand-in provider API, never the
    /// provider's catalog URL. The token still works there, so no hold opens.
    /// The helper's runner is the harness's launch check: a helper that
    /// dropped the address gets no runner started, and the test fails at
    /// that refusal, before any request is sent.
    @Test("an unrecognized opencode failure probes the token at the stand-in provider API")
    func testUnrecognizedFailureProbesStandIn() async throws {
        let token = Token(provider: .claudeApi, number: 7, model: "claude-sonnet-5-5")
        try await withTokenWorld("token-unrecognized", tokens: [token]) { world in
            try world.tools.write(scenario: StandInScenario(reviews: [.init()], directives: [
                .reply("opencode/claude_api/run-forbidden.json", tool: "opencode", account: nil, onPrompt: 2),
            ]))
            let reviewerLogin = try await world.owner.addLogin(.codex, name: "Reviewer", deadline: deadline)
            let tokenID = try await world.add(token, name: "Claude API")
            let builder = try await world.owner.connect("Builder", role: .builder, login: tokenID)
            let reviewer = try await world.owner.connect("Reviewer", role: .reviewer, login: reviewerLogin)
            try await world.owner.waitUntilRunning([builder, reviewer])
            let task = try await world.owner.addReadyTask(
                title: "A token run fails in a way no rule names", criteria: criteria, folder: world.work).task

            // The runner logs only the probe's verdict. "works" needs the
            // stand-in's reply: the catalog URL would refuse a made-up token.
            let seatLog = world.folder.logs.appendingPathComponent("seat-\(builder.contractString).log")
            func logged() throws -> String {
                FileManager.default.fileExists(atPath: seatLog.path)
                    ? try String(contentsOf: seatLog, encoding: .utf8) : ""
            }
            try await eventually("the runner's sign-in probe was answered", deadline: deadline) {
                if RunningHelper.runnerRefused(folder: world.folder) {
                    throw EndToEndFailure("the helper started its runner without the stand-in provider address")
                }
                let text = try logged()
                if text.contains("the token's validity request was not answered") {
                    throw EndToEndFailure("the runner's sign-in probe reached no stand-in")
                }
                return text.contains("the token's validity request says works")
            }
            #expect(try logged().contains("the failed tool run reads as failed"))
            let probes = try world.providerAPI.calls().filter {
                $0.path == "/v1/models" && $0.headers.values.contains { $0.contains(token.marker) }
            }
            #expect(probes.count >= 2, "the token check at Add and the runner's probe: \(probes.count)")

            // The server has the failed run once the builder gives the task
            // back; only then are the log's events read, from the server.
            let released = try await world.follower.wait(
                for: "the builder released the task after the failed run", deadline: deadline,
                failing: {
                    ($0.type == .credentialSignedOut && $0.subjectID == tokenID)
                        || ($0.type == .holdOpened && $0.taskID == task)
                },
                where: { $0.type == .taskReleased && $0.taskID == task && $0.actorID == builder })
            var log: [EventRecord] = []
            var after = 0
            while true {
                let page = try await world.owner.events(afterSeq: after, limit: 500, wait: nil)
                if page.events.isEmpty { break }
                log += page.events
                after = page.nextAfterSeq
            }
            #expect(log.contains { $0.seq == released.seq }, "the read includes the release")
            #expect(!log.contains { $0.type == .credentialSignedOut && $0.subjectID == tokenID },
                    "a token that works is not signed out")
            #expect(!log.contains { $0.type == .holdOpened && $0.taskID == task }, "no hold opened on the task")
            #expect(!RunningHelper.runnerRefused(folder: world.folder))
            try await stopTokenSeats(world, [builder, reviewer])
            try await checkTokenKept(world, tokens: [token], runs: try world.opencodeRuns().count)
        }
    }

    /// ADR 0024 item 12: the OpenAI API's 429 with insufficient_quota is a
    /// limit on the spend window. The run hands off at once to the next
    /// token below, of another provider, which runs its own model.
    @Test("a token at its spend limit writes credential.limit_reached and hands off with credential.switched")
    func testSpendLimitHandsOff() async throws {
        let spent = Token(provider: .openaiApi, number: 2, model: "gpt-6.2-sol")
        let next = Token(provider: .geminiApi, number: 3, model: "gemini-4-neon")
        try await withTokenWorld("token-spend-limit", tokens: [spent, next]) { world in
            try world.tools.write(scenario: StandInScenario(reviews: [.init()], directives: [
                .reply("opencode/openai_api/run-limit-spend.json", tool: "opencode", account: nil, onPrompt: 2),
            ]))
            let reviewerLogin = try await world.owner.addLogin(.codex, name: "Reviewer", deadline: deadline)
            let spentID = try await world.add(spent, name: "OpenAI API")
            let nextID = try await world.add(next, name: "Gemini API")
            let builder = try await world.owner.connect("Builder", role: .builder, login: spentID)
            let reviewer = try await world.owner.connect("Reviewer", role: .reviewer, login: reviewerLogin)
            try await world.owner.waitUntilRunning([builder, reviewer])

            let task = try await world.owner.addReadyTask(
                title: "A token at its spend limit", criteria: criteria, folder: world.work).task
            _ = try await world.handoffWorld.waitForDone(task)
            let log = await wholeLog(world)
            let found = try inOrder(log, after: try firstPassed(log, task: task).seq, [
                .type(.credentialLimitReached) { $0.subjectID == spentID && $0.id("seat_id") == builder },
                .type(.credentialSwitched) {
                    $0.subjectID == nextID && $0.id("from_credential_id") == spentID
                        && $0.id("seat_id") == builder && $0.string("model") == next.model
                },
                .type(.criterionStarted) { $0.taskID == task },
                .type(.criterionPassed) { $0.taskID == task },
                .type(.taskSubmitted) { $0.taskID == task },
                .type(.reviewPassed) { $0.taskID == task },
                .type(.taskDone) { $0.taskID == task },
            ])
            #expect(found[0].string("window") == "spend", "the limit is on the spend window")
            #expect(log.filter { $0.type == .credentialLimitReached }.count == 1)
            let limited = try await world.owner.credentials().credentials.first { $0.credential.id == spentID }
            #expect(limited?.credential.limitedUntil == nil, "a spend limit has no reset time")

            let runs = try world.opencodeRuns()
            #expect(runs.map { model(of: $0) } == [spent.model, spent.model, next.model],
                    "the builder went on with the Gemini API token's model")
            try await checkHandoff(world.handoffWorld, task: task, builder: builder, recoveries: [.handedOff])
            try await stopTokenSeats(world, [builder, reviewer])
            try await checkTokenKept(world, tokens: [spent, next], runs: 3)
        }
    }

    /// FR-077, ADR 0024 items 15 and 16: the run reports its spend from
    /// the catalog's price as it goes, and the runner stops the tool once
    /// it reaches the token's per-run ceiling; the task is then held with
    /// `budget`, and Needs you opens Task budget reached.
    @Test("a token run that crosses its per-run ceiling is held with budget")
    func testRunCeilingHoldsWithBudget() async throws {
        // claude-sonnet-5-5 costs $2 per million input tokens: each step of
        // 10,000 input tokens is $0.02, so the first one crosses $0.03 only
        // on the second step.
        let token = Token(provider: .claudeApi, number: 4, model: "claude-sonnet-5-5", ceiling: "0.03")
        try await withTokenWorld("token-ceiling", tokens: [token]) { world in
            try world.tools.write(scenario: StandInScenario(
                reviews: [.init()], opencodeToolSteps: 4,
                opencodeStepTokens: .init(input: 10000, output: 0), opencodeStepSeconds: 0.5))
            let reviewerLogin = try await world.owner.addLogin(.codex, name: "Reviewer", deadline: deadline)
            let tokenID = try await world.add(token, name: "Claude API")
            let builder = try await world.owner.connect("Builder", role: .builder, login: tokenID)
            let reviewer = try await world.owner.connect("Reviewer", role: .reviewer, login: reviewerLogin)
            try await world.owner.waitUntilRunning([builder, reviewer])

            let task = try await world.owner.addReadyTask(
                title: "A token run crosses its ceiling", criteria: criteria, folder: world.work).task
            let held = try await world.follower.wait(
                for: "the budget hold", deadline: 180,
                failing: { $0.taskID == task && ($0.type == .taskCancelled || $0.type == .criterionPassed) },
                where: { $0.taskID == task && $0.type == .holdOpened })
            #expect(held.string("reason") == HoldReason.budget.rawValue)
            let costs = await world.follower.events(of: task).filter { $0.type == .costReported }
            let spent = costs.compactMap { $0.payload["spend"]?.numberValue }.reduce(0, +)
            #expect(!costs.isEmpty && costs.allSatisfy { $0.actorID == builder }, "the builder reported spend")
            #expect(spent >= 0.03 && spent < 0.1, "the spend crossed the ceiling and stopped near it: \(spent)")
            #expect(costs.last.map { $0.seq < held.seq } == true, "spend was reported before the hold")
            let item = try await world.follower.wait(for: "Task budget reached", deadline: deadline) {
                $0.type == .inboxOpened && $0.taskID == task
            }
            let items = try await world.owner.listInbox(afterSeq: nil, wait: nil).items
            #expect(items.first { $0.id == item.subjectID }?.kind == .taskBudgetReached)
            let page = try await world.owner.task(id: task)
            #expect(page.criteria.allSatisfy { $0.state != .passed }, "no criterion passed past the ceiling")
            let steps = try world.opencodeRuns().count
            #expect(steps == 1, "one opencode run, stopped at its ceiling")
            try await stopTokenSeats(world, [builder, reviewer])
            try await checkTokenKept(world, tokens: [token], runs: 1)
        }
    }

    /// FR-077 and the budget rule's task cap: a token run whose reported
    /// spend, priced from the catalog, crosses the task's own cap is held
    /// with `budget` by the shipped rule "Projects pause when they reach
    /// their budget", and Needs you opens Task budget reached. The token's
    /// per-run ceiling is far above the spend, so the runner stops nothing
    /// and the hold is the rule's, not the ceiling's.
    @Test("a token run whose spend crosses the task's cap is held with budget")
    func testTaskCapHoldsWithBudget() async throws {
        // claude-sonnet-5-5 costs $2 per million input tokens: two tool
        // steps of 10,000 input tokens are $0.04, past the task's $0.03 cap
        // and far below the token's $2.00 ceiling.
        let cap = Decimal(string: "0.03")!
        let token = Token(provider: .claudeApi, number: 7, model: "claude-sonnet-5-5", ceiling: "2.00")
        try await withTokenWorld("token-task-cap", tokens: [token]) { world in
            try world.tools.write(scenario: StandInScenario(
                reviews: [.init()], opencodeToolSteps: 2, opencodeStepTokens: .init(input: 10000, output: 0)))
            // The harness turns the shipped rules off; the task cap is this
            // one rule's, so it is turned on again.
            let rules = try await world.owner.listRules().rules
            let budgetRule = try #require(rules.first { $0.version.key == "project_budget_pause" }?.rule.id)
            _ = try await world.owner.enableRule(ruleID: budgetRule, key: IdempotencyKey()).completedResult()
            let reviewerLogin = try await world.owner.addLogin(.codex, name: "Reviewer", deadline: deadline)
            let tokenID = try await world.add(token, name: "Claude API")
            let builder = try await world.owner.connect("Builder", role: .builder, login: tokenID)
            let reviewer = try await world.owner.connect("Reviewer", role: .reviewer, login: reviewerLogin)
            try await world.owner.waitUntilRunning([builder, reviewer])

            let title = "A token run crosses its task's cap"
            guard let task = try await world.owner.addTask(
                AddTaskRequest(title: title, priority: .normal, workReference: world.work.path, state: .backlog),
                key: IdempotencyKey()).completedResult()?.taskID else {
                throw EndToEndFailure("add_task answered no task")
            }
            _ = try await world.owner.completeContract(taskID: task, CompleteContractRequest(
                title: title, details: "Made by the end-to-end run.",
                criteria: criteria.map { CriterionInput(text: $0) }
                    + [CriterionInput(text: "An independent reviewer agrees.", kind: .review)],
                budgetCap: cap, workReference: world.work.path), key: IdempotencyKey()).completedResult()

            let held = try await world.follower.wait(
                for: "the budget hold", deadline: 180,
                failing: { $0.taskID == task && ($0.type == .taskCancelled || $0.type == .taskSubmitted) },
                where: { $0.taskID == task && $0.type == .holdOpened })
            #expect(held.string("reason") == HoldReason.budget.rawValue)
            #expect(held.id("rule_id") == budgetRule, "the task cap's rule held it, not the per-run ceiling")
            let costs = await world.follower.events(of: task).filter { $0.type == .costReported && $0.seq < held.seq }
            let spent = costs.compactMap { $0.payload["spend"]?.numberValue }.reduce(0, +)
            #expect(!costs.isEmpty && costs.allSatisfy { $0.actorID == builder }, "the builder reported spend")
            #expect(spent >= 0.03 && spent < 2, "the reported spend crossed the cap, below the ceiling: \(spent)")
            let item = try await world.follower.wait(for: "Task budget reached", deadline: deadline) {
                $0.type == .inboxOpened && $0.taskID == task
            }
            let items = try await world.owner.listInbox(afterSeq: nil, wait: nil).items
            #expect(items.first { $0.id == item.subjectID }?.kind == .taskBudgetReached)
            let page = try await world.owner.task(id: task)
            #expect(page.task.spent >= cap, "the task's spend is at or past its cap")
            try await stopTokenSeats(world, [builder, reviewer])
            try await checkTokenKept(world, tokens: [token], runs: try world.opencodeRuns().count)
        }
    }

    /// FR-077, ADR 0024 item 15: a run on a model with no catalog price
    /// never starts. The server refuses such a model at Add credential,
    /// and the runner, given one anyway, ends before opencode is run.
    @Test("a run on a model with no price never starts")
    func testUnpricedModelNeverStarts() async throws {
        let token = Token(provider: .claudeApi, number: 5, model: "claude-haiku-5-5")
        try await withTokenWorld("token-unpriced", tokens: [token]) { world in
            #expect(ModelCatalog.tokenEntry(for: .claudeApi)?.model("claude-haiku-5-5") == nil,
                    "the Claude API's snapshot has no price for the model")
            let id = UUID()
            try await world.helper.send(.token(credentialID: id, provider: token.provider, token: token.marker))
            do {
                _ = try await world.owner.addCredential(AddCredentialRequest(
                    credentialID: id, kind: .apiToken, provider: .claudeApi, name: "Unpriced",
                    maskedLabel: MaskedLabel.forToken(token.marker), model: token.model, runSpendCeiling: "2.00"),
                    key: IdempotencyKey()).completedResult()
                Issue.record("Add credential accepted a model the snapshot does not list")
            } catch let error as TransportError {
                #expect(error.code == .invalid && error.status == 422)
            }
            #expect(try await world.owner.credentials().credentials.allSatisfy { $0.credential.id != id })

            let support = try world.folder.folder("unpriced-support")
            let runner = try EndToEnd.program("LeverageRunner")
            let environment = [
                EnvironmentKeys.path: "/usr/bin:/bin:/usr/sbin:/sbin",
                EnvironmentKeys.home: try world.folder.folder("unpriced-home").path,
                EnvironmentKeys.apiURL: EndToEnd.apiURL.absoluteString,
                EnvironmentKeys.seatToken: "made-up-seat-token-never-sent",
                EnvironmentKeys.seatRole: SeatRole.builder.rawValue,
                EnvironmentKeys.provider: Provider.claudeApi.rawValue,
                EnvironmentKeys.credentialKind: CredentialKind.apiToken.rawValue,
                EnvironmentKeys.model: "claude-haiku-5-5",
                EnvironmentKeys.runSpendCeiling: "2.00",
                EnvironmentKeys.toolPath: world.tools.tool("opencode").path,
                EnvironmentKeys.toolVersion: "2.0.0-standin",
                EnvironmentKeys.supportDir: support.path,
                // As the helper gives it: a token run's sign-in probe goes
                // to the stand-in provider API (FR-074).
                EnvironmentKeys.providerAPIBase: world.providerAPI.endpoint.absoluteString,
            ]
            let process = try await Subprocess.start(
                SubprocessRequest(executable: runner.path, arguments: [], environment: environment,
                                  gracePeriod: .seconds(5)),
                input: Data((token.marker + "\n").utf8))
            let result = await process.wait()
            #expect(result.termination == .exited(1), "the runner ends as refused before any tool runs")
            let logged = String(decoding: result.standardError, as: UTF8.self)
            #expect(logged.contains("claude-haiku-5-5"), "it says which model has no price")
            #expect(!logged.contains(token.marker))
            #expect(try world.opencodeRuns().isEmpty, "opencode never ran")
            let runs = support.appendingPathComponent("runs").path
            let made = FileManager.default.fileExists(atPath: runs)
                ? try FileManager.default.contentsOfDirectory(atPath: runs) : []
            #expect(made.isEmpty, "no run folder was made")
            try (logged).write(to: world.folder.logs.appendingPathComponent("unpriced-runner.log"),
                               atomically: true, encoding: .utf8)
        }
    }

    /// FR-082: a seat on a Claude login, on a model the Claude API's
    /// catalog does not list, hands off within its provider to a Claude
    /// API token, and the run uses the token's own model.
    @Test("a Claude login on a model the Claude API does not list hands off to a token, which runs its own model")
    func testLoginToClaudeAPIToken() async throws {
        let token = Token(provider: .claudeApi, number: 6, model: "claude-sonnet-5-5")
        let loginModel = "claude-haiku-5-5"
        try await withTokenWorld("login-to-token", tokens: [token]) { world in
            let one = UUID()
            let account = world.handoffWorld.accountFolder(one)
            try world.tools.write(scenario: StandInScenario(reviews: [.init()], directives: [
                .reply("claude/run-limit-five-hour.json", tool: "claude", account: account,
                       onPrompt: 2, resetInSeconds: 3600, times: 1),
            ]))
            #expect(ModelCatalog.tokenEntry(for: .claudeApi)?.model(loginModel) == nil,
                    "the Claude API's catalog does not list the login's model")
            let reviewerLogin = try await world.owner.addLogin(.codex, name: "Reviewer", deadline: deadline)
            _ = try await world.owner.addLogin(
                .claude, name: "One", id: one, model: loginModel, strengthRank: 1, deadline: deadline)
            let tokenID = try await world.add(token, name: "Claude API")
            // The seat's own model, which the Claude API's catalog does not list.
            guard let builder = try await world.owner.connectSeat(
                ConnectSeatRequest(name: "Builder", role: .builder, model: loginModel, credentialID: one),
                key: IdempotencyKey()).completedResult()?.seatID else {
                throw EndToEndFailure("connect_seat answered no seat")
            }
            let reviewer = try await world.owner.connect("Reviewer", role: .reviewer, login: reviewerLogin)
            try await world.owner.waitUntilRunning([builder, reviewer])

            let task = try await world.owner.addReadyTask(
                title: "A login hands off to a token", criteria: criteria, folder: world.work).task
            _ = try await world.handoffWorld.waitForDone(task)
            let log = await wholeLog(world)
            try inOrder(log, after: try firstPassed(log, task: task).seq, [
                .type(.credentialLimitReached) { $0.subjectID == one && $0.id("seat_id") == builder },
                .type(.credentialSwitched) {
                    $0.subjectID == tokenID && $0.id("from_credential_id") == one
                        && $0.string("model") == token.model
                },
                .type(.criterionStarted) { $0.taskID == task },
                .type(.criterionPassed) { $0.taskID == task },
                .type(.taskDone) { $0.taskID == task },
            ])
            let claudeWork = try world.tools.calls().filter {
                $0.tool == "claude" && $0.argv.contains { $0.contains("LEVERAGE-") }
            }
            #expect(!claudeWork.isEmpty && claudeWork.allSatisfy { $0.argv.contains(loginModel) },
                    "the login ran its own model")
            let runs = try world.opencodeRuns()
            #expect(runs.count == 1 && runs.allSatisfy { model(of: $0) == token.model },
                    "the token's run used the token's model")
            try await checkHandoff(world.handoffWorld, task: task, builder: builder, recoveries: [.handedOff])
            try await stopTokenSeats(world, [builder, reviewer])
            try await checkTokenKept(world, tokens: [token], runs: 1)
        }
    }
}

/// Stops the seats and waits until every process their runs started is
/// gone: HandoffWorld.stopSeats, but the stand-in provider API, which runs
/// until the test ends and names the test's folder, is not one of them.
private func stopTokenSeats(_ world: CredentialsHarness, _ seats: [UUID]) async throws {
    for seat in seats { try await world.owner.stopAndWait(seat: seat) }
    try await eventually("every process the runs started ended", deadline: 30) {
        try await Processes.startedBy(world.helper.process.processID, orNaming: world.folder.url)
            .filter { !$0.command.contains("provider_api.py") }.isEmpty
    }
}

/// The model an opencode run was given: `--model leverage/<model>`.
private func model(of call: StandInCall) -> String? {
    guard let at = call.argv.firstIndex(of: "--model"), at + 1 < call.argv.count else { return nil }
    let value = call.argv[at + 1]
    return value.hasPrefix("leverage/") ? String(value.dropFirst("leverage/".count)) : nil
}

/// FR-069's acceptance line, after the seats have stopped: `runs` opencode
/// runs, each with the token in its key variable only; the runner that
/// started each with no token in its arguments or environment; the token
/// in no file of the test's folder but the stand-in provider API's own;
/// no run folder left; and none after the helper starts again, which also
/// removes one a crash would have left.
private func checkTokenKept(_ world: CredentialsHarness, tokens: [Token], runs: Int) async throws {
    let markers = tokens.map(\.marker)
    let key = try #require(ProviderTables.generated.harness(for: tokens[0].provider)?.tool?.keyVariable?.value,
                           "the token's harness has a key variable")
    let opencode = try world.tools.calls().filter { $0.tool == "opencode" }
    #expect(opencode.filter { $0.argv.first == "run" }.count == runs, "\(runs) opencode runs")
    for call in opencode {
        let text = (call.argv + [call.cwd] + call.env.map { "\($0.key)=\($0.value)" }).joined(separator: "\n")
        #expect(!markers.contains { text.contains($0) }, "no token in an argument or the environment's other values")
        if call.argv.first == "run" {
            #expect(call.env[key] == "[token]", "the token is in \(key)")
            #expect(call.env.filter { $0.value == "[token]" }.keys.sorted() == [key])
            let parent = try #require(call.parent, "the stand-in recorded its parent")
            #expect(parent.program == "LeverageRunner", "opencode was started by the runner: \(parent.program)")
            #expect(parent.read, "the runner's arguments and environment were read")
            #expect(!parent.holdsToken, "the runner's arguments and environment hold no token")
        }
    }
    #expect(try world.tools.calls().filter { $0.tool != "opencode" }.allSatisfy { $0.parent == nil })

    let support = world.folder.support
    let runFolders = support.appendingPathComponent("runs", isDirectory: true)
    func leftRuns() throws -> [String] {
        guard FileManager.default.fileExists(atPath: runFolders.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: runFolders.path)
    }
    #expect(try leftRuns().isEmpty, "no run folder remains after the runs")

    // The helper's next start removes a folder that a crashed run left.
    await world.helper.stop()
    let crashed = runFolders.appendingPathComponent(UUID().contractString, isDirectory: true)
    try FileManager.default.createDirectory(at: crashed, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    try Data("left by a run that crashed\n".utf8).write(to: crashed.appendingPathComponent("opencode.db"))
    let again = try RunningHelper(token: world.helperToken, folder: world.folder, tools: world.tools,
                                  providerAPIBase: world.providerAPI.endpoint)
    do {
        try await eventually("the helper removed the left run folder", deadline: 30) { try leftRuns().isEmpty }
    } catch {
        await again.stop()
        throw error
    }
    let restarted = await again.stop()
    try? (restarted.standardOutput + restarted.standardError).write(
        to: world.folder.logs.appendingPathComponent("helper-restarted.log"))

    // No file holds a token: the provider API's own scenario and record,
    // which a provider's server would hold, and the test's list of its
    // secrets are the only ones that may. The stand-ins' own program files,
    // copied in unchanged, are not files a run wrote: only their state is
    // looked in.
    let standIns = world.tools.root.resolvingSymlinksInPath().path + "/"
    let state = world.tools.state.resolvingSymlinksInPath().path + "/"
    let allowed = [
        world.tools.state.appendingPathComponent("provider-api", isDirectory: true).resolvingSymlinksInPath().path + "/",
        world.folder.url.appendingPathComponent("secrets.txt").resolvingSymlinksInPath().path,
        world.folder.url.appendingPathComponent("token-markers.txt").resolvingSymlinksInPath().path,
    ]
    var holding: [String] = []
    let walker = FileManager.default.enumerator(at: world.folder.url, includingPropertiesForKeys: [.isRegularFileKey])
    while let url = walker?.nextObject() as? URL {
        let path = url.resolvingSymlinksInPath().path
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
              !allowed.contains(where: { path == $0 || path.hasPrefix($0) }),
              !path.hasPrefix(standIns) || path.hasPrefix(state),
              let data = try? Data(contentsOf: url) else { continue }
        if markers.contains(where: { data.range(of: Data($0.utf8)) != nil }) { holding.append(path) }
    }
    #expect(holding.isEmpty, "files that hold a token: \(holding)")
}
