import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

// FR-077, ADR 0024 item 16: a builder reports a token run's priced spend in
// report_cost, and a run stopped at its per-run ceiling with
// run_ceiling_reached, after which it waits on hold instead of giving the
// task back.
extension BuilderFlowTests {
    private func runOneCriterion(_ driver: ScriptedDriver, until done: @escaping @Sendable (Harness) -> Bool)
        async throws -> Harness {
        let harness = try Harness()
        let loop = harness.loop(.builder, driver: driver)
        let claim = Fixture.claim(taskID, criteria: [criteria()[0]], workReference: harness.existingWork.path)
        scriptCommands(harness)
        harness.api.script {
            $0.claimNextTask = { _ in .completed(claim, key: "k", command: .claim) }
        }
        nextTaskThenNone(harness, loop: loop) { done(harness) }
        #expect(await runToEnd(loop, deadline: .seconds(5)) == 0)
        return harness
    }

    @Test("a token run's spend goes in report_cost, and no run_ceiling_reached with it")
    func reportsSpend() async throws {
        let driver = ScriptedDriver { _, _ in
            .answerSpending("LEVERAGE-EVIDENCE: proof.txt", tokens: 12, spend: Decimal(string: "0.0096048")!)
        }
        let harness = try await runOneCriterion(driver) { !$0.calls(.submitTask).isEmpty }
        let report = try #require(harness.calls(.reportCost).first?.body)
        #expect(report["tokens"]?.intValue == 12)
        #expect(report["spend"] == .number(0.0096048))
        #expect(report["run_ceiling_reached"] == nil)
        #expect(harness.calls(.submitTask).count == 1)
    }

    @Test("a run stopped at its ceiling is reported with run_ceiling_reached and the task is held, not given back")
    func ceilingHolds() async throws {
        let driver = ScriptedDriver { _, _ in .fail(.spendCeilingReached(tokens: 3_000_000, spend: 6)) }
        let harness = try await runOneCriterion(driver) { !$0.calls(.reportCost).isEmpty }
        let report = try #require(harness.calls(.reportCost).first?.body)
        #expect(report["run_ceiling_reached"] == .bool(true))
        #expect(report["spend"] == .number(6))
        #expect(report["tokens"]?.intValue == 3_000_000)
        // The flow gave nothing back: only the loop's own stop at the end of
        // the test releases what the seat holds.
        #expect(harness.calls(.releaseTask).allSatisfy { $0.body?["reason"] == .string("stopping") })
        let afterReport = harness.operations.drop { $0 != .reportCost }.dropFirst()
        #expect(afterReport.first != .releaseTask)
        #expect(harness.calls(.passCriterion).isEmpty)
        #expect(harness.calls(.submitTask).isEmpty)
        #expect(driver.runs.count == 1)
    }
}
