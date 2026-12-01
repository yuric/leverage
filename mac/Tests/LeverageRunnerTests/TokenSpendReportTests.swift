import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

/// FR-077: spend a provider billed is reported. A token run that fails part
/// way reports the requests it finished; a check or a draft that sends no
/// result reports its spend with report_cost on its task, with
/// run_ceiling_reached when its run stopped at the ceiling. A login reports
/// what it did before.
@Suite("Token spend reports", .timeLimit(.minutes(Patience.minutes(2))))
struct TokenSpendReportTests {
    @Test("a token run that fails after two step_finish lines has paid for both")
    func failedRunPaid() async throws {
        let setup = try OpenCodeTranslationTests.Setup()
        try setup.tools.write(scenario: StandInScenario(opencodeToolSteps: 2, opencodeErrorStatus: 500))
        let run = try setup.run()
        let driver = try setup.driver(run)

        let result = try await driver.execute(
            prompt: OpenCodeTranslationTests.buildPrompt, in: setup.work, purpose: .build)

        guard case .failed(.exited(1), .process?) = result else {
            Issue.record("not a failed run with its record: \(result)")
            return
        }
        // Each step: 2,100 x 2 + 40 x 10 dollars per million, on Sonnet.
        #expect(driver.spent(by: result) == RunSpent(tokens: 4_280, spend: Decimal(string: "0.0092")!))
    }

    @Test("a login's failed run, whatever it printed, has paid for nothing")
    func loginFailedRunPaidNothing() throws {
        let setup = try DriverTests.Setup()
        let driver = try setup.driver(DriverTests.cases[0])
        let record = ToolRunRecord(
            termination: .exited(1),
            standardOutput: Data(OpenCodeTranslationTests.step("tool-calls", input: 1_000, output: 1).utf8),
            standardError: Data())
        #expect(driver.spent(by: .failed(.exited(1), .process(record))) == .none)
    }

    @Test("a builder reports the spend of a token run that failed part way, and gives the task back")
    func builderReportsFailedSpend() async throws {
        let harness = try Harness()
        let driver = ScriptedDriver { _, _ in .fail(.exited(1)) }
        driver.payOnFailure(RunSpent(tokens: 4_280, spend: Decimal(string: "0.0092")!))
        let loop = harness.loop(.builder, driver: driver)
        let taskID = UUID()
        let claim = Fixture.claim(
            taskID, criteria: [Fixture.criterion(taskID, 1, "The copy names this year's prices.")],
            workReference: harness.existingWork.path)
        harness.api.script {
            $0.claimNextTask = { _ in .completed(claim, key: "k", command: .claim) }
            $0.acknowledgeTaskBriefing = { _, _, _ in Fixture.done(.acknowledgeBriefing) }
            $0.startCriterion = { _, _, _ in Fixture.done(.startCriterion) }
            $0.releaseTask = { _, _, _ in Fixture.done(.release) }
            $0.heartbeatTask = { _, _ in Fixture.beat() }
        }
        BuilderFlowTests().nextTaskThenNone(harness, loop: loop) { !harness.calls(.releaseTask).isEmpty }

        _ = await runToEnd(loop, deadline: .seconds(10))

        let report = try #require(harness.calls(.reportCost).first?.body)
        #expect(report["tokens"]?.intValue == 4_280)
        #expect(report["spend"] == .number(0.0092))
        #expect(report["run_ceiling_reached"] == nil)
    }

    @Test("a check job stopped at its ceiling reports with run_ceiling_reached on its task, and sends no result")
    func checkJobCeiling() async throws {
        let harness = try Harness()
        let driver = ScriptedDriver { _, _ in .fail(.spendCeilingReached(tokens: 3_000_000, spend: 6)) }
        let input = JobFixture.checkInput()

        let end = try await CheckJob(context: harness.context(driver: driver))
            .run(JobFixture.checkClaim(), input: input)

        #expect(end == .noResult)
        #expect(driver.runs.count == 1, "no second run past the ceiling")
        let call = try #require(harness.calls(.reportCost).first)
        #expect(harness.calls(.reportCost).count == 1)
        #expect(call.path["id"] == input.taskID.contractString)
        #expect(call.body?["run_ceiling_reached"] == .bool(true))
        #expect(call.body?["spend"] == .number(6))
        #expect(call.body?["tokens"]?.intValue == 3_000_000)
    }

    @Test("a check job whose token runs failed part way reports their spend; a verdict carries it instead")
    func checkJobFailedSpend() async throws {
        let harness = try Harness()
        let driver = ScriptedDriver { _, _ in .fail(.exited(1)) }
        driver.payOnFailure(RunSpent(tokens: 10, spend: Decimal(string: "0.25")!))

        let end = try await CheckJob(context: harness.context(driver: driver))
            .run(JobFixture.checkClaim(), input: JobFixture.checkInput())

        #expect(end == .noResult)
        let call = try #require(harness.calls(.reportCost).first)
        #expect(call.body?["spend"] == .number(0.5))
        #expect(call.body?["tokens"]?.intValue == 20)
        #expect(call.body?["run_ceiling_reached"] == nil)

        let count = Counter()
        let second = ScriptedDriver { prompt, _ in
            if count.increment() == 1 { return .fail(.exited(1)) }
            let nonce = JobFixture.nonce(of: prompt) ?? ""
            return .answerSpending(
                "LEVERAGE-VERDICT-\(nonce): PASSED\nLEVERAGE-REASON-\(nonce): Fine.", tokens: 5,
                spend: Decimal(string: "0.1")!)
        }
        second.payOnFailure(RunSpent(tokens: 10, spend: Decimal(string: "0.25")!))
        let other = try Harness()
        let result = try await CheckJob(context: other.context(driver: second))
            .run(JobFixture.checkClaim(), input: JobFixture.checkInput())
        guard case .result(let request) = result else {
            Issue.record("no result: \(result)")
            return
        }
        #expect(request.spend == Decimal(string: "0.35"))
        #expect(request.tokens == 15)
        #expect(other.calls(.reportCost).isEmpty)
    }

    @Test("a login's check job with no verdict reports no cost, as before")
    func loginCheckJobReportsNothing() async throws {
        let harness = try Harness()
        let driver = ScriptedDriver { _, _ in .fail(.exited(1)) }
        let end = try await CheckJob(context: harness.context(driver: driver))
            .run(JobFixture.checkClaim(), input: JobFixture.checkInput())
        #expect(end == .noResult)
        #expect(harness.calls(.reportCost).isEmpty)
    }

    @Test("a draft job stopped at its ceiling reports with run_ceiling_reached on its task")
    func draftJobCeiling() async throws {
        let harness = try Harness()
        let driver = ScriptedDriver { _, _ in .fail(.spendCeilingReached(tokens: 7, spend: 2)) }
        let input = JobFixture.draftInput()
        let end = try await DraftJob(context: harness.context(driver: driver)).run(JobFixture.draftClaim(), input: input)
        #expect(end == .noResult)
        let call = try #require(harness.calls(.reportCost).first)
        #expect(call.path["id"] == input.taskID.contractString)
        #expect(call.body?["run_ceiling_reached"] == .bool(true))
    }

    private func reviewHarness(_ driver: ScriptedDriver) throws -> (Harness, ReviewerFlowTests, RunnerLoop) {
        let harness = try Harness()
        let tests = ReviewerFlowTests()
        let loop = tests.reviewer(harness, driver: driver)
        harness.api.script { $0.reportCost = { _, _, _ in Fixture.done(.reportCost) } }
        harness.next([NextItem(kind: .review)], then: loop)
        return (harness, tests, loop)
    }

    @Test("a token review that fails after two step_finish lines reports that spend, then is given back")
    func reviewFailedSpend() async throws {
        let driver = ScriptedDriver { _, _ in .fail(.exited(1)) }
        driver.payOnFailure(RunSpent(tokens: 4_280, spend: Decimal(string: "0.0092")!))
        let (harness, tests, loop) = try reviewHarness(driver)

        #expect(await runToEnd(loop) == 0)

        let call = try #require(harness.calls(.reportCost).first)
        #expect(call.path["id"] == tests.taskID.contractString)
        #expect(call.body?["tokens"]?.intValue == 4_280)
        #expect(call.body?["spend"] == .number(0.0092))
        #expect(call.body?["run_ceiling_reached"] == nil)
        #expect(!harness.calls(.releaseReview).isEmpty)
        #expect(harness.calls(.giveVerdict).isEmpty)
    }

    @Test("a token review stopped at its ceiling reports with run_ceiling_reached, then is given back")
    func reviewCeiling() async throws {
        let driver = ScriptedDriver { _, _ in .fail(.spendCeilingReached(tokens: 3_000_000, spend: 6)) }
        let (harness, tests, loop) = try reviewHarness(driver)

        #expect(await runToEnd(loop) == 0)

        let call = try #require(harness.calls(.reportCost).first)
        #expect(call.path["id"] == tests.taskID.contractString)
        #expect(call.body?["run_ceiling_reached"] == .bool(true))
        #expect(call.body?["spend"] == .number(6))
        #expect(call.body?["tokens"]?.intValue == 3_000_000)
        #expect(!harness.calls(.releaseReview).isEmpty)
    }

    @Test("a refused report does not stop the review being given back")
    func reviewReportRefused() async throws {
        let driver = ScriptedDriver { _, _ in .fail(.spendCeilingReached(tokens: 1, spend: 1)) }
        let (harness, _, loop) = try reviewHarness(driver)
        harness.api.script { $0.reportCost = { _, _, _ in Fixture.refused(.forbidden, .reportCost) } }

        #expect(await runToEnd(loop) == 0)
        #expect(!harness.calls(.releaseReview).isEmpty)
    }

    @Test("a login's review that fails sends no report_cost")
    func loginReviewReportsNothing() async throws {
        let driver = ScriptedDriver { _, _ in .fail(.exited(1)) }
        let (harness, _, loop) = try reviewHarness(driver)

        #expect(await runToEnd(loop) == 0)

        #expect(harness.calls(.reportCost).isEmpty)
        #expect(!harness.calls(.releaseReview).isEmpty)
    }
}
