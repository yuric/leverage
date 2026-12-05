import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

// Three release acceptance lines of the Handoff section (docs/PRD.md,
// "Release acceptance criteria") proven end to end, beside the runs of
// HandoffEndToEndTests.swift:
// - the run continues on another provider's credential because it is the
//   next one in the owner's handoff order (one order of adding, two handoff
//   orders, two different outcomes);
// - with the next account signed out, the Needs you item the run opens is
//   the one the app's notification is posted from;
// - every recovery time is within the ceiling the owner set in Workspace
//   settings, and the app's plain-language Activity is rendered from the
//   run's own log.
// These tests, and every interrupted run of HandoffEndToEndTests.swift
// but the wait for a reset, set the ceiling with the command Rules >
// Workspace settings sends; these and three of those write what they read
// from the API (HandoffCapture). scripts/e2e_handoff.sh hands each
// capture, on a Mac, to the app lane's HandoffCaptureRenderTests, and CI's
// macOS job does the same with the Linux job's captures: the app's own
// InboxWatcher and TaskLog show them there.

private let criteria = ["criterion-1.txt exists.", "criterion-2.txt exists."]

/// The recovery time ceiling the handoff tests set as the owner. Below the
/// 900 s working bar, so a run checked against the bar alone would not be
/// checked against the owner's ceiling.
let ownerCeilingSeconds = 600

/// Sets the recovery time ceiling as the Workspace settings form does, and
/// reads it back.
func setOwnerCeiling(_ world: HandoffWorld, seconds: Int = ownerCeilingSeconds) async throws -> Int {
    let outcome = try await world.owner.changeWorkspaceSettings(
        ChangeWorkspaceSettingsRequest(recoveryTimeCeilingSeconds: .set(seconds)), key: IdempotencyKey())
    _ = try outcome.completedResult()
    let read = try await world.owner.workspaceSettings()
    let ceiling = try #require(read.recoveryTimeCeilingSeconds, "the settings read returns the ceiling")
    #expect(ceiling == seconds)
    return ceiling
}

/// The task page has one recovery time, closed and within the owner's
/// ceiling; returns the page.
@discardableResult
func checkWithinCeiling(_ world: HandoffWorld, task: UUID, ceiling: Int) async throws -> TaskPage {
    let page = try await world.owner.task(id: task)
    #expect(page.recoveryTimes.count == 1, "\(page.recoveryTimes)")
    for time in page.recoveryTimes {
        let seconds = time.seconds ?? Int.max
        #expect(time.endedAt != nil && seconds <= ceiling, "recovery time of \(seconds) s against \(ceiling) s")
    }
    return page
}

/// Every recovery time of the task is closed and within the owner's
/// ceiling; then writes the capture the app lane shows.
func checkCeilingAndCapture(
    _ world: HandoffWorld, task: UUID, stopped: UUID, continued: UUID, handedOff: Bool, ceiling: Int,
    notice: HandoffCapture.Notice? = nil
) async throws {
    let page = try await checkWithinCeiling(world, task: task, ceiling: ceiling)
    try HandoffCapture(
        taskID: task, stopped: stopped, continued: continued, handedOff: handedOff, ceilingSeconds: ceiling,
        notice: notice, page: page, credentials: try await world.owner.credentials()
    ).write(under: world.folder.url)
}

/// What the app's watcher reads to post the notification of `item`, read
/// while it is open, with the item's `inbox.opened` from the log.
func captureNotice(_ world: HandoffWorld, item: InboxItem, task: UUID) async throws -> HandoffCapture.Notice {
    let inbox = try await world.owner.listInbox(afterSeq: nil, wait: nil)
    #expect(inbox.items.contains { $0.id == item.id && $0.state == .open }, "the item is open when read")
    let opened = try await world.follower.wait(
        for: "the item's inbox.opened", deadline: 60,
        where: { $0.type == .inboxOpened && $0.subjectID == item.id })
    #expect(opened.taskID == task && opened.seq == item.openedSeq)
    return HandoffCapture.Notice(
        itemID: item.id, opened: opened, inbox: inbox, credentials: try await world.owner.credentials(),
        board: try await world.owner.board(), page: try await world.owner.task(id: task))
}

/// Reorders as the Handoff tab does; returns the command's key.
private func reorder(_ world: HandoffWorld, _ order: [UUID]) async throws -> IdempotencyKey {
    let key = IdempotencyKey()
    _ = try await world.owner.reorderCredentials(.init(order: order), key: key).completedResult()
    let list = try await world.owner.credentials()
    try #require(list.credentials.map(\.credential.id) == order, "the handoff order is the owner's")
    return key
}

/// The stand-in tool a login of `provider` runs in.
private func toolName(_ provider: Provider) -> String {
    provider == .gemini ? "agy" : provider.rawValue
}

/// The builder's own build prompts (`LEVERAGE-` in the prompt) in `tool`.
private func buildCalls(_ world: HandoffWorld, tool: String) throws -> [StandInCall] {
    try world.tools.calls().filter { $0.tool == tool && $0.argv.contains { $0.contains("LEVERAGE-") } }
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

/// V56: the owner's handoff order picks which other provider the run goes
/// on with. Both cases add the logins in one order (Reviewer, Claude,
/// Gemini, then the builder's Codex "Team"); only the order the owner then
/// sets differs, and a different login must take over in each. Neither
/// the order of adding nor "the newest login" nor "the oldest" passes both.
@Suite("A limit hands the task to the next login in the owner's order", .serialized, .enabled(if: handoffEnabled))
struct HandoffOrderEndToEndTests {
    @Test("Team, Gemini, Claude: the run goes on with Gemini")
    func testOrderPicksGemini() async throws {
        try await run("order-picks-gemini", first: .gemini)
    }

    @Test("Team, Claude, Gemini: the run goes on with Claude")
    func testOrderPicksClaude() async throws {
        try await run("order-picks-claude", first: .claude)
    }

    private func run(_ name: String, first chosen: Provider) async throws {
        try await withHandoffWorld(name) { world in
            let reviewerLogin = UUID(), team = UUID(), claude = UUID(), gemini = UUID()
            try world.tools.write(scenario: StandInScenario(reviews: [.init()], directives: [
                .reply("codex/run-limit-five-hour.json", tool: "codex", account: world.accountFolder(team),
                       onPrompt: 2, resetInSeconds: 3600, times: 1),
            ]))
            // Antigravity keeps one sign-in for the whole Mac: the owner
            // signed in to it before adding a Gemini login.
            try world.tools.signIn("agy")
            let ceiling = try await setOwnerCeiling(world)
            _ = try await world.addLogin(.codex, name: "Reviewer", id: reviewerLogin)
            _ = try await world.addLogin(.claude, name: "Claude", id: claude)
            _ = try await world.addLogin(.gemini, name: "Gemini", id: gemini)
            _ = try await world.addLogin(.codex, name: "Team", id: team)
            #expect(try await world.owner.credentials().credentials.map(\.credential.id)
                == [reviewerLogin, claude, gemini, team], "added in the same order in both cases")
            let (expected, passedOver) = chosen == .gemini ? (gemini, claude) : (claude, gemini)
            let reorderKey = try await reorder(world, [reviewerLogin, team, expected, passedOver])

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
            let otherTool = toolName(chosen == .claude ? .gemini : .claude)
            #expect(try !buildCalls(world, tool: toolName(chosen)).isEmpty, "the builder went on in \(toolName(chosen))")
            #expect(try buildCalls(world, tool: otherTool).isEmpty, "the passed-over login never ran")

            try await checkHandoff(world, task: task, builder: builder, recoveries: [.handedOff])
            try await checkCeilingAndCapture(
                world, task: task, stopped: team, continued: expected, handedOff: true, ceiling: ceiling)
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
            let ceiling = try await setOwnerCeiling(world)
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
            let notice = try await captureNotice(world, item: item, task: task)

            _ = try await world.owner.followed(
                "Sign in again on Two", try await world.owner.signInAgain(credentialID: two, key: IdempotencyKey()))
            _ = try await world.waitForDone(task)
            let log = await world.follower.seen.sorted { $0.seq < $1.seq }
            #expect(log.filter { $0.type == .inboxOpened }.count == 1, "the run opened one item")
            #expect(log.contains { $0.type == .credentialSwitched && $0.subjectID == two })

            try await checkHandoff(world, task: task, builder: builder, recoveries: [.waited])
            try await checkCeilingAndCapture(
                world, task: task, stopped: one, continued: two, handedOff: false, ceiling: ceiling, notice: notice)
            try await world.stopSeats([builder, reviewer])
        }
    }
}
