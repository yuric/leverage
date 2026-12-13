import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

@MainActor
@Suite("Run transcripts on the task page")
struct RunTranscriptTests {
    private let taskID = UUID()

    private func run(
        _ position: Int, provider: String? = "claude", model: String? = "opus", interruption: RunInterruption? = nil,
        event: UUID? = nil, ended: Bool = true, state: TranscriptState = .complete,
        reason: TranscriptUnavailableReason? = nil, thread: String? = nil, summaries: [String]? = nil
    ) -> TaskRun {
        TaskRun(
            id: UUID(), taskID: taskID, position: position, seatID: UUID(), credentialID: nil, provider: provider,
            model: model, startedAt: Date(timeIntervalSince1970: 1_780_000_000), interruption: interruption,
            interruptionEventID: event, endedAt: ended ? Date(timeIntervalSince1970: 1_780_000_100) : nil,
            providerThreadID: thread, transcriptState: state, unavailableReason: reason, entryCount: 1,
            transcriptPath: "/v1/owner/tasks/\(taskID)/runs/x/transcript", commitSummaries: summaries)
    }

    private func event(_ type: EventType, seq: Int) -> EventRecord {
        TaskScreenFixtures.event(type, seq: seq, taskID: taskID, actorKind: .owner)
    }

    // MARK: the log

    @Test("a run attaches to its own interruption event and to no other")
    func attaches() {
        let limit = event(.credentialLimitReached, seq: 2)
        let signedOut = event(.credentialSignedOut, seq: 4)
        let other = event(.taskClaimed, seq: 1)
        let first = run(1, interruption: .limit, event: limit.id)
        let second = run(2, interruption: .signedOut, event: signedOut.id)
        let third = run(3, ended: false)
        let entries = TaskLog.entries(
            events: [other, limit, signedOut], names: [], criteria: [], runs: [first, second, third])
        #expect(entries.map(\.seq) == [1, 2, 4])
        #expect(entries.map { $0.run?.position } == [nil, 1, 2])
    }

    @Test("a run naming another kind of event is not attached to it")
    func onlyInterruptions() {
        let claimed = event(.taskClaimed, seq: 1)
        let stray = run(1, event: claimed.id)
        let entries = TaskLog.entries(events: [claimed], names: [], criteria: [], runs: [stray])
        #expect(entries.first?.run == nil)
    }

    @Test("the sentence is the same with or without runs")
    func sentenceKept() {
        let limit = event(.credentialLimitReached, seq: 1)
        let with = TaskLog.entries(
            events: [limit], names: [], criteria: [], runs: [run(1, interruption: .limit, event: limit.id)])
        let without = TaskLog.entries(events: [limit], names: [], criteria: [])
        #expect(with.map(\.text) == without.map(\.text))
    }

    // MARK: the Runs list

    @Test("The run shows untrusted paths escaped and copies only the plain suggested message")
    func commitSummary() throws {
        let summary = ReadyToCommit(
            added: ["bad\nname\u{202E}"], changed: ["README"], removed: ["old"], incomplete: ["Path limit"],
            checks: [.init(command: "swift test", line: "swift test --filter NoMatch", exitStatus: 0),
                     .init(command: "pytest", line: nil, exitStatus: nil)],
            evidence: ["Example evidence"], message: "Fix *example* $(sample)\n\nTask 7")
        let row = RunRow(run(1, summaries: [try #require(summary.note())]))
        let (window, host) = ProbeWindow.host(TaskRunsSection(rows: [row], open: { _ in }))
        defer { window.close() }
        #expect(AXProbe.contains("Ready to commit", in: host))
        let display = try #require(row.commitSummaries.first)
        #expect(display.incomplete == "Path limit")
        #expect(display.evidence == "Example evidence")
        #expect(display.files.contains(#"bad\u000Aname\u202E"#))
        #expect(display.files.contains("README"))
        #expect(display.files.contains("old"))
        #expect(display.checks.contains("swift test --filter NoMatch"))
        #expect(display.checks.contains("exit 0"))
        #expect(display.checks.contains("pytest"))
        #expect(display.checks.contains("not shown"))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(display.copyMessage(to: board))
        #expect(board.string(forType: .string) == summary.message)
        #expect(RunRow(run(2)).commitSummaries.isEmpty)
        #expect(RunRow(run(3, summaries: ["Ready to commit\n{"])).commitSummaries.isEmpty)
    }

    @Test("One run shows each valid note in transcript order even when another note is malformed")
    func multipleSummaries() throws {
        func note(_ message: String) throws -> String {
            let summary = ReadyToCommit(added: [], changed: [], removed: [], incomplete: [], checks: [],
                                        evidence: [message], message: message)
            return try #require(summary.note())
        }
        let notes = try [note("Z first"), "Ready to commit\n{", note("A next"), note("A next")]
        let row = RunRow(run(1, summaries: notes))
        #expect(row.commitSummaries.map(\.message) == ["Z first", "A next", "A next"])
        let (window, host) = ProbeWindow.host(TaskRunsSection(rows: [row], open: { _ in }))
        defer { window.close() }
        for position in 1...3 {
            #expect(AXProbe.contains("Ready to commit · \(position) of 3", in: host))
        }
    }

    @Test("a row names the run, its provider and model, how it ended and its transcript")
    func rowText() {
        let row = RunRow(run(2, provider: "codex", model: nil, interruption: .limit, state: .complete))
        #expect(row.title == "Run 2 · \(ProviderNames.name(.codex)) · Default model")
        #expect(row.ending == "Stopped at a limit")
        #expect(row.transcriptText == "Complete")
        #expect(RunRow(run(1, model: "opus")).title.hasSuffix("· opus"))
    }

    @Test("each way a run ends reads in plain words")
    func endings() {
        #expect(RunRow(run(1, interruption: .limit)).ending == "Stopped at a limit")
        #expect(RunRow(run(1, interruption: .signedOut)).ending == "Signed out")
        #expect(RunRow(run(1)).ending == "Ended")
        #expect(RunRow(run(1, ended: false)).ending == "In progress")
    }

    @Test("each transcript state and reason reads in plain words")
    func states() {
        #expect(RunRow(run(1, state: .recording)).transcriptText == "Recording")
        #expect(RunRow(run(1, state: .complete)).transcriptText == "Complete")
        #expect(RunRow(run(1, state: .truncated)).transcriptText == "Part of this transcript was cut or not stored.")
        #expect(
            RunRow(run(1, state: .unavailable, reason: .connectsOnItsOwn)).transcriptText
                == "The agent connects on its own, so Leverage could not record it.")
        #expect(
            RunRow(run(1, state: .unavailable, reason: .notRecorded)).transcriptText
                == "Nothing was recorded for this run.")
    }

    @Test("the model lists runs oldest first and none for a task without runs")
    func modelRows() async {
        let owner = FakeOwnerAPI()
        let page = TaskPage(
            task: TaskSummary(id: taskID, title: "Task", state: .working), reviewerSeatExists: true, asOfSeq: 1,
            runs: [run(2), run(1)])
        owner.script { $0.task = { _ in page } }
        let model = TaskPageModel(taskID: taskID, api: owner, noteRead: { _ in })
        await model.load()
        #expect(model.runRows.map(\.run.position) == [1, 2])

        let none = FakeOwnerAPI()
        let empty = TaskPage(
            task: TaskSummary(id: taskID, title: "Task", state: .working), reviewerSeatExists: true, asOfSeq: 1)
        none.script { $0.task = { _ in empty } }
        let bare = TaskPageModel(taskID: taskID, api: none, noteRead: { _ in })
        await bare.load()
        #expect(bare.runRows.isEmpty)
    }

    // MARK: the sheet

    private func entry(_ position: Int, _ kind: TranscriptEntryKind, _ text: String, cut: Bool = false) -> TranscriptEntry {
        TranscriptEntry(
            position: position, kind: kind, text: text, truncated: cut,
            recordedAt: Date(timeIntervalSince1970: 1_780_000_000))
    }

    @Test("the sheet reads the run's transcript and shows its entries in order with their labels")
    func loads() async throws {
        let shown = run(1, state: .truncated, thread: "thread-123")
        let transcript = TaskRunTranscript(
            run: shown,
            entries: [
                entry(2, .toolResult, "ok"), entry(0, .prompt, "Do it"), entry(1, .agent, "Working"),
                entry(3, .toolCall, "ls", cut: true), entry(4, .note, "Stopped at a limit"),
            ])
        let owner = FakeOwnerAPI()
        owner.script { $0.taskRunTranscript = { _, _ in transcript } }
        let model = RunTranscriptModel(run: shown, api: owner)
        #expect(model.state == .loading)
        await model.load()
        #expect(model.state == .loaded)
        #expect(model.rows.map(\.kind) == ["Prompt", "Agent", "Tool result", "Tool call", "Note"])
        #expect(model.rows.map(\.text) == ["Do it", "Working", "ok", "ls", "Stopped at a limit"])
        #expect(model.rows.map(\.isCut) == [false, false, false, true, false])
        #expect(model.stateLine == "Part of this transcript was cut or not stored.")
        #expect(model.threadLine == "Provider thread: thread-123")
        #expect(model.title == "Transcript of run 1")
        let call = try owner.call(at: 0)
        #expect(call.operation == .getOwnerTaskRunTranscript)
        #expect(call.path["rid"] == shown.id.contractString)
        #expect(call.path["id"] == taskID.contractString)
    }

    @Test("a failed read shows an error and Try again reads it again")
    func retries() async {
        let shown = run(1)
        let counter = Counter()
        let owner = FakeOwnerAPI()
        let entries = [entry(0, .prompt, "Do it")]
        owner.script {
            $0.taskRunTranscript = { _, _ in
                if counter.next() == 1 { throw URLError(.notConnectedToInternet) }
                return TaskRunTranscript(run: shown, entries: entries)
            }
        }
        let model = RunTranscriptModel(run: shown, api: owner)
        await model.load()
        #expect(model.state == .failed(.cannotReach))
        #expect(model.rows.isEmpty)
        await model.load()
        #expect(model.state == .loaded)
        #expect(model.rows.map(\.text) == ["Do it"])
        #expect(model.threadLine == nil)
    }

    @Test("the task page opens and closes the sheet for a run")
    func opens() {
        let model = TaskPageModel(taskID: taskID, api: FakeOwnerAPI(), noteRead: { _ in })
        let shown = run(1)
        model.openTranscript(shown)
        #expect(model.transcript?.run == shown)
        model.closeTranscript()
        #expect(model.transcript == nil)
    }

    @Test("no sentence of the copy uses a banned word")
    func copyIsPlain() {
        for text in RunTranscriptCopy.allTexts {
            #expect(BannedTerms.found(in: text).isEmpty, "\(text)")
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}
