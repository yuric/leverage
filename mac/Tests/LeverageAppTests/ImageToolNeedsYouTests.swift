import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

private typealias Fixtures = NeedsYouFixtures

/// "Needs an agent with an image tool" (FR-038): a picture prompt sent while
/// no connected agent has declared an image tool waits in Blocked until one
/// does.
@MainActor
@Suite("Needs you: an image tool")
struct ImageToolNeedsYouTests {
    @Test("the item names the task, says when it closes, and offers Open Agents and Cancel")
    func waitingForAnImageTool() async throws {
        let item = Fixtures.item(.noImageTool, seq: 5, choices: [.openAgents, .cancel, .other], facts: [:])
        let owner = Fixtures.owner(open: Locked([item]))
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in }, timing: .quick)
        await model.load()

        let row = try #require(model.rows.first)
        #expect(row.heading == "Needs an agent with an image tool")
        #expect(row.body == "“Fix the totals on the invoice page” makes a picture, and no agent that is on has an image tool. "
            + "Connect or turn on an agent the app runs with Antigravity or Codex, or connect one of your own by HTTP "
            + "calls that has an image tool. The task goes on when it does.")
        #expect(row.buttons.map(\.action) == [.openAgents, .cancelTask])
        #expect(NeedsYouCopy.needed(for: .noImageTool)
            == "This closes when an agent with an image tool connects or is turned on, or the task is cancelled.")
    }

    // FR-038: the harnesses named are the ones whose descriptors say an agent
    // the app runs there has an image tool, never a list kept in the app.
    @Test("the body names the harnesses with an image tool, from their descriptors")
    func harnessNames() {
        func tables(_ harnesses: [Harness]) -> ProviderTables {
            ProviderTables(providers: [], harnesses: Harness.allCases.map { harness in
                let actual = harness.descriptor
                return HarnessDescriptor(harness: harness, displayName: actual.displayName, runtime: actual.runtime,
                    acceptedLogins: actual.acceptedLogins, acceptedTokenWireFamilies: actual.acceptedTokenWireFamilies,
                    canReview: actual.canReview, canAct: actual.canAct, canRunCommands: actual.canRunCommands,
                    hasImageTool: harnesses.contains(harness), tool: actual.tool)
            })
        }
        #expect(NeedsYouWords.imageToolHarnesses(ProviderTables.generated) == "Antigravity or Codex")
        #expect(NeedsYouWords.imageToolHarnesses(tables([.codex])) == "Codex")
        #expect(NeedsYouWords.imageToolHarnesses(tables([.agy, .grok, .codex])) == "Antigravity, Codex or Grok Build")
        #expect(NeedsYouWords.imageToolHarnesses(tables([])) == nil)
    }

    @Test("the board and the task log say what the task waits for")
    func boardAndLog() {
        #expect(BoardCopy.chip(for: .noImageTool)?.text == "Needs an image tool")
        #expect(BoardCopy.note(for: .noImageTool)?.text == "It waits until an agent with an image tool connects.")
        #expect(AnalyticsCopy.reason(.noImageTool).text == "An agent with an image tool")
    }
}
