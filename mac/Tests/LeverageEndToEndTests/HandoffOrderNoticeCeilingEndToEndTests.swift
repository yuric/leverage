import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

// Three release acceptance lines of the Handoff section (docs/PRD.md,
// "Release acceptance criteria") proven end to end, beside the six runs of
// HandoffEndToEndTests.swift:
// - the run continues on another provider's credential because it is the
//   next one in the owner's handoff order (two orders, two outcomes);
// - with the next account signed out, the Needs you item the run opens is
//   the one the app's notification is posted from;
// - every recovery time is within the ceiling the owner set in Workspace
//   settings, and the app's plain-language Activity is rendered from the
//   run's own log.
// Each test sets the ceiling with the same command Rules > Workspace
// settings sends, and writes what it read from the API (HandoffCapture),
// which scripts/e2e_handoff.sh hands, on a Mac, to the app lane's
// HandoffCaptureRenderTests: the app's own InboxWatcher and TaskLog show
// it there. Linux, where CI runs this file, has no LeverageApp.

private let criteria = ["criterion-1.txt exists.", "criterion-2.txt exists."]

/// Below the 900 s working bar, so a run checked against the bar alone
/// would not be checked against the owner's ceiling.
private let ownerCeilingSeconds = 600

/// Sets the recovery time ceiling as the Workspace settings form does, and
/// reads it back.
private func setCeiling(_ world: HandoffWorld, seconds: Int) async throws -> Int {
    let outcome = try await world.owner.changeWorkspaceSettings(
        ChangeWorkspaceSettingsRequest(recoveryTimeCeilingSeconds: .set(seconds)), key: IdempotencyKey())
    _ = try outcome.completedResult()
    let read = try await world.owner.workspaceSettings()
    let ceiling = try #require(read.recoveryTimeCeilingSeconds, "the settings read returns the ceiling")
    #expect(ceiling == seconds)
    return ceiling
}

/// Every recovery time of the task is closed and within the owner's ceiling.
private func checkCeiling(_ page: TaskPage, ceiling: Int, count: Int) {
    #expect(page.recoveryTimes.count == count, "\(page.recoveryTimes)")
    for time in page.recoveryTimes {
        let seconds = time.seconds ?? Int.max
        #expect(time.endedAt != nil && seconds <= ceiling, "recovery time of \(seconds) s against \(ceiling) s")
    }
}

/// Reorders as the Handoff tab does; returns the command's key.
private func reorder(_ world: HandoffWorld, _ order: [UUID]) async throws -> IdempotencyKey {
    let key = IdempotencyKey()
    _ = try await world.owner.reorderCredentials(.init(order: order), key: key).completedResult()
    let list = try await world.owner.credentials()
    try #require(list.credentials.map(\.credential.id) == order, "the handoff order is the owner's")
    return key
}

/// The builder runs on its own build prompts (`LEVERAGE-` in the prompt) in
/// `tool`.
private func buildCalls(_ world: HandoffWorld, tool: String) throws -> [StandInCall] {
    try world.tools.calls().filter { $0.tool == tool && $0.argv.contains { $0.contains("LEVERAGE-") } }
}

/// The stand-in tool a login of `provider` runs in.
private func toolName(_ provider: Provider) -> String {
    provider == .gemini ? "agy" : provider.rawValue
}

/// Long-polls the inbox from `after` until an item that matches opens.
private func nextInboxItem(
    _ world: HandoffWorld, after: Int, deadline seconds: Double = 120, _ matches: (InboxItem) -> Bool
) async throws -> InboxItem {
    let deadline = Date().addingTimeInterval(seconds)
    var cursor = after
    while true {
        let left = deadline.timeIntervalSinceNow
        guard left > 0 else { throw EndToEndFailure("no Needs you item opened within \(Int(seconds)) s") }
        let page = try await world.owner.listInbox(afterSeq: cursor, wait: min(20, max(1, Int(left))))
        if let item = page.items.first(where: matches) { return item }
        cursor = page.nextAfterSeq
    }
}

/// V56: the owner's handoff order, not the order the logins were added in,
/// picks which other provider the run goes on with.
@Suite("A limit hands the task to the next login in the owner's order", .serialized, .enabled(if: handoffEnabled))
struct HandoffOrderEndToEndTests {
    @Test("Gemini added last but placed first: the run goes on with Gemini")
    func testOrderPicksGemini() async throws {
        try await run("order-picks-gemini", added: [.claude, .gemini], chosen: .gemini)
    }

    @Test("Claude added last but placed first: the run goes on with Claude")
    func testOrderPicksClaude() async throws {
        try await run("order-picks-claude", added: [.gemini, .claude], chosen: .claude)
    }

    /// The builder is on Codex "Team". Two other providers' logins are
    /// added below it in `added` order, then the owner moves the last one
    /// added above the other. Team's limit must hand the task to `chosen`.
    private func run(_ name: String, added: [Provider], chosen: Provider) async throws {
        try await withHandoffWorld(name) { world in
            let reviewerLogin = UUID(), team = UUID()
            try world.tools.write(scenario: StandInScenario(reviews: [.init()], directives: [
                .reply("codex/run-limit-five-hour.json", tool: "codex", account: world.accountFolder(team),
                       onPrompt: 2, resetInSeconds: 3600, times: 1),
            ]))
            // Antigravity keeps one sign-in for the whole Mac: the owner
            // signed in to it before adding a Gemini login.
            try world.tools.signIn("agy")
            let ceiling = try await setCeiling(world, seconds: ownerCeilingSeconds)
            _ = try await world.addLogin(.codex, name: "Reviewer", id: reviewerLogin)
            _ = try await world.addLogin(.codex, name: "Team", id: team)
            var logins: [Provider: UUID] = [:]
            for provider in added {
                logins[provider] = try await world.addLogin(provider, name: provider.descriptor.displayName)
            }
            let first = try #require(logins[added[0]]), last = try #require(logins[added[1]])
            #expect(try await world.owner.credentials().credentials.map(\.credential.id)
                == [reviewerLogin, team, first, last], "added in this order")
            let reorderKey = try await reorder(world, [reviewerLogin, team, last, first])
            let expected = try #require(logins[chosen]), passedOver = chosen == added[0] ? last : first
            try #require(expected == last, "the owner's move decides, not the order of adding")

            let builder = try await world.owner.connect("Builder", role: .builder, login: team)
            let reviewer = try await world.owner.connect("Reviewer", role: .reviewer, login: reviewerLogin)
            try await world.owner.waitUntilRunning([builder, reviewer])
            let task = try await world.owner.addReadyTask(
                title: "Limit, the owner's order", criteria: criteria, folder: world.work).task
            _ = try await world.waitForDone(task)

            let log = await world.follower.seen.sorted { $0.seq < $1.seq }
            let passed = try #require(log.first { $0.taskID == task && $0.type == .criterionPassed })
            try inOrder(log, after: passed.seq, [
                .type(.credentialLimitReached) { $0.subjectID == team && $0.id("seat_id") == builder },
                .type(.credentialSwitched) {
                    $0.subjectID == expected && $0.id("from_credential_id") == team
                        && $0.string("model") == HandoffWorld.defaultModel(chosen)
                },
                .type(.criterionStarted) { $0.taskID == task },
                .type(.taskDone) { $0.taskID == task },
            ])
            #expect(log.contains { $0.type == .credentialOrderChanged && $0.commandID == reorderKey.value },
                    "the owner's move is in the log")
            let switches = log.filter { $0.type == .credentialSwitched }
            #expect(switches.map(\.subjectID) == [expected], "one switch, to the first in the owner's order")
            #expect(!switches.contains { $0.subjectID == passedOver })
            let chosenTool = toolName(chosen), otherTool = toolName(chosen == .claude ? .gemini : .claude)
            #expect(try !buildCalls(world, tool: chosenTool).isEmpty, "the builder went on in \(chosenTool)")
            #expect(try buildCalls(world, tool: otherTool).isEmpty, "the passed-over login never ran")

            try await checkHandoff(world, task: task, builder: builder, recoveries: [.handedOff])
            let page = try await world.owner.task(id: task)
            checkCeiling(page, ceiling: ceiling, count: 1)
            try HandoffCapture(
                taskID: task, stopped: team, continued: expected, handedOff: true, ceilingSeconds: ceiling,
                notice: nil, page: page, credentials: try await world.owner.credentials()
            ).write(under: world.folder.url)
            try await world.stopSeats([builder, reviewer])
        }
    }
}

/// V58 and V59: a limit while the next login is signed out. The item the
/// run opens is captured while it is open, for the app's watcher.
@Suite("A limit while the next login is signed out: the notice and the ceiling", .serialized,
       .enabled(if: handoffEnabled))
struct HandoffNoticeEndToEndTests {
    @Test("the item the run opens names Two and is captured open; the wait stays within the owner's ceiling")
    func testNoticeAndCeiling() async throws {
        try await withHandoffWorld("notice-and-ceiling") { world in
            let reviewerLogin = UUID(), one = UUID(), two = UUID()
            try world.tools.write(scenario: StandInScenario(reviews: [.init()], directives: [
                .reply("claude/run-limit-five-hour.json", tool: "claude", account: world.accountFolder(one),
                       onPrompt: 2, resetInSeconds: 3600, times: 1),
            ]))
            let ceiling = try await setCeiling(world, seconds: ownerCeilingSeconds)
            _ = try await world.addLogin(.codex, name: "Reviewer", id: reviewerLogin)
            _ = try await world.addLogin(.claude, name: "One", id: one)
            _ = try await world.addLogin(.claude, name: "Two", id: two)
            try world.signOutInTool("claude", account: world.accountFolder(two))
            _ = try await world.owner.followed(
                "Verify of Two", try await world.owner.verifyCredential(credentialID: two, key: IdempotencyKey()),
                expected: .failed)

            let builder = try await world.owner.connect("Builder", role: .builder, login: one)
            let reviewer = try await world.owner.connect("Reviewer", role: .reviewer, login: reviewerLogin)
            try await world.owner.waitUntilRunning([builder, reviewer])
            let before = await world.follower.seen.map(\.seq).max() ?? 0

            let task = try await world.owner.addReadyTask(
                title: "Limit, next signed out, noticed", criteria: criteria, folder: world.work).task
            let item = try await nextInboxItem(world, after: before) { $0.kind == .accountSignedOut }
            #expect(item.credentialID == two && item.state == .open)
            // What the app's watcher reads to post the notification, read
            // while the item is open.
            let inbox = try await world.owner.listInbox(afterSeq: nil, wait: nil)
            #expect(inbox.items.contains { $0.id == item.id && $0.state == .open })
            let notice = HandoffCapture.Notice(
                itemID: item.id, inbox: inbox, credentials: try await world.owner.credentials(),
                board: try await world.owner.board(), page: try await world.owner.task(id: task))

            _ = try await world.owner.followed(
                "Sign in again on Two", try await world.owner.signInAgain(credentialID: two, key: IdempotencyKey()))
            _ = try await world.waitForDone(task)
            let log = await world.follower.seen.sorted { $0.seq < $1.seq }
            // The captured item is the one this run's log opened, for this task.
            let opened = try #require(log.first { $0.type == .inboxOpened && $0.subjectID == item.id })
            #expect(opened.taskID == task && opened.string("kind") == "account_signed_out")
            #expect(log.filter { $0.type == .inboxOpened }.count == 1, "the run opened one item")
            #expect(log.contains { $0.type == .credentialSwitched && $0.subjectID == two })

            try await checkHandoff(world, task: task, builder: builder, recoveries: [.waited])
            let page = try await world.owner.task(id: task)
            checkCeiling(page, ceiling: ceiling, count: 1)
            try HandoffCapture(
                taskID: task, stopped: one, continued: two, handedOff: false, ceilingSeconds: ceiling,
                notice: notice, page: page, credentials: try await world.owner.credentials()
            ).write(under: world.folder.url)
            try await world.stopSeats([builder, reviewer])
        }
    }
}
