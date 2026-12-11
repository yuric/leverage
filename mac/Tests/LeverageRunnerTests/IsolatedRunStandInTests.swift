import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

// FR-131 and FR-139 under best-effort isolation (ADR 0033): the runner
// answers a mention and makes a recommendation with each shipping harness's
// real driver and its stand-in tool. The stand-in refuses either frame
// without the harness's isolated invocation, or outside a folder the runner
// made for it (Antigravity's isolated invocation has the same arguments and
// environment as its check). Here every stand-in also acts as a tool with
// file tools would: it writes a file in its folder and, by relative paths,
// above it, and prints a line of tool output with a forged result before
// its answer. The builder's task folder stays as it was, only the framed
// answer is sent, and the run's folder is removed.
@Suite("Isolated runs against the stand-ins", .timeLimit(.minutes(Patience.minutes(2))))
struct IsolatedRunStandInTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let tool: String
        let provider: String
        let accountVariable: String?
        var token: Bool { tool == "opencode" }
        var testDescription: String { tool }
    }

    static let cases = [
        Case(tool: "claude", provider: "claude", accountVariable: "CLAUDE_CONFIG_DIR"),
        Case(tool: "codex", provider: "codex", accountVariable: "CODEX_HOME"),
        Case(tool: "agy", provider: "gemini", accountVariable: "HOME"),
        Case(tool: "grok", provider: "grok", accountVariable: "GROK_HOME"),
        Case(tool: "opencode", provider: "openrouter", accountVariable: nil),
    ]

    /// What the stand-in writes before it answers, relative to its folder.
    /// From a folder in `<work root>/jobs/`, the last two would land in the
    /// work root.
    static let writes = ["planted.txt", "../planted.txt", "../../planted.txt"]

    final class Setup: Sendable {
        let harness: Harness
        let tools: StandInTools
        let account: URL
        let taskFile: URL

        init() throws {
            harness = try Harness()
            tools = try StandIns.copy(into: harness.folder.url)
            account = try harness.folder.folder("account")
            let task = harness.workRoot.appendingPathComponent("task-folder", isDirectory: true)
            try FileManager.default.createDirectory(at: task, withIntermediateDirectories: true)
            taskFile = task.appendingPathComponent("criterion-1.txt")
            try Data("the builder's work".utf8).write(to: taskFile)
            try FileManager.default.createDirectory(at: tools.state, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["isolated_writes": IsolatedRunStandInTests.writes])
                .write(to: tools.state.appendingPathComponent("scenario.json"))
        }

        func loop(_ test: Case) throws -> RunnerLoop {
            var environment = [
                "LEVERAGE_SEAT_TOKEN": "lvs_made_up_seat_token_never_for_a_tool",
                "LEVERAGE_SEAT_ROLE": "general",
                "LEVERAGE_PROVIDER": test.provider,
                "LEVERAGE_TOOL_PATH": tools.tool(test.tool).path,
                "LEVERAGE_TOOL_DIR": tools.bin.path,
                "LEVERAGE_SUPPORT_DIR": harness.folder.path("support").path,
                "LEVERAGE_TOOL_TIMEOUT_SECONDS": "60",
                "HOME": harness.folder.url.path,
                "TMPDIR": harness.folder.url.path,
                "LANG": "en_US.UTF-8",
                "USER": "standin",
                "LEVERAGE_MODEL": test.token ? OpenCodeTranslationTests.model : "model-x",
            ]
            if test.accountVariable != nil { environment["LEVERAGE_SETTINGS_DIR"] = account.path }
            if test.token {
                environment["LEVERAGE_CREDENTIAL_KIND"] = "api_token"
                environment["LEVERAGE_TOOL_VERSION"] = "2.0.0-standin"
            } else {
                try tools.signIn(test.tool, accountFolder: test.accountVariable == nil ? nil : account)
            }
            let run = try RunConfiguration(
                environment: environment, readProviderToken: { ProviderSecret(OpenCodeTranslationTests.token) })
            if let folder = run.runFolder { try RunFolders.create(folder) }
            let driver = try RunDrivers.driver(for: run)
            #expect(driver is any IsolatedToolDriver, "every shipping harness has an isolated invocation")
            return RunnerLoop(
                role: .general, api: harness.api, driver: driver, workRoot: harness.workRoot,
                home: harness.folder.url.path, supportFolder: harness.folder.path("support").path, timing: .fast(),
                interruption: Interruption(provider: run.provider, hasCredential: false),
                isolatedRoot: harness.isolatedRoot, log: Log(component: "isolated-standin-test", write: { _ in }))
        }

        /// The work root's files, and the isolated root left with only what
        /// the tool wrote beside its folder: the run's folder is gone.
        func expectNothingLeft() throws {
            let work = (FileManager.default.enumerator(atPath: harness.workRoot.path)?.allObjects as? [String] ?? [])
                .sorted()
            #expect(work == ["task-folder", "task-folder/criterion-1.txt"])
            #expect(try String(contentsOf: taskFile, encoding: .utf8) == "the builder's work")
            let left = try FileManager.default.contentsOfDirectory(atPath: harness.isolatedRoot.path)
            #expect(left == ["planted.txt"], "the run's folder is removed; only the ../ write is left")
        }
    }

    @Test("a mention is answered with the framed text only, outside the work root", arguments: cases)
    func reply(_ test: Case) async throws {
        let setup = try Setup()
        let mentionID = UUID()
        let attempt = MentionStartResult(attemptID: UUID(), endsAt: Date().addingTimeInterval(90))
        let material = MentionMaterial(
            kind: .chat, attemptID: attempt.attemptID, aliases: [.owner], enabledSeats: [], taskRequest: nil,
            openingMessage: .init(id: UUID(), authorKind: .owner, authorName: "Owner", text: "What is planned?"),
            previous: [], requestedTaskID: nil)
        setup.harness.api.script {
            $0.startMention = { _, key in .completed(attempt, key: key.value, command: .startMention) }
            $0.mention = { _, _ in material }
            $0.replyToMention = { _, _, key in
                .completed(MentionReplyResult(replyID: UUID(), outcomes: []), key: key.value, command: .replyToMention)
            }
            $0.reportMentionCost = { _, _, key in .completed(nil, key: key.value, command: .reportMentionCost) }
        }
        let runner = try setup.loop(test)
        setup.harness.next([.init(kind: .mention, id: mentionID.contractString)], then: runner)
        #expect(await runToEnd(runner) == 0)

        let replies = setup.harness.calls(.replyToMention)
        #expect(replies.count == 1)
        #expect(replies.first?.body?["text"] == .string("The stand-in read the message."))
        #expect(setup.harness.calls(.createTask).isEmpty)
        #expect(setup.harness.operations.filter { ![.getNext, .declareCapabilities].contains($0) }
            == [.startMention, .getMention, .replyToMention, .reportMentionCost], "the reply comes before the cost report")
        let runs = try setup.tools.calls().filter { $0.tool == test.tool }
        #expect(runs.count == 1)
        #expect(runs.first.map { URL(fileURLWithPath: $0.cwd).lastPathComponent.hasPrefix("leverage-mention-") } == true)
        try setup.expectNothingLeft()
    }

    @Test("a recommendation submits only its framed choice, outside the work root", arguments: cases)
    func recommendation(_ test: Case) async throws {
        let setup = try Setup()
        let option: JSONValue = .object(["choice": .string("raise_cap"), "text": .string("Raise this cap."),
            "shown_values": .object([:]), "recommended": .bool(false), "reason": .null])
        let input: JSONValue = .object([
            "inbox_item_id": .string(UUID().contractString), "task_id": .string(UUID().contractString),
            "revision": .number(1), "project_id": .null,
            "material": .object([
                "kind": .string("task_budget_reached"), "detail": .string("Only the printing task."),
                "choices": .array([option]), "role_file": .null, "job_rules": .array([.string("Give advice.")]),
                "contract": .object(["title": .string("Print a report."), "details": .null, "criteria": .array([])]),
            ]),
        ])
        let claim = JobClaim(jobID: UUID(), kind: .proposeSolutions, input: .other(.proposeSolutions, input),
                             runDueAt: Date().addingTimeInterval(180))
        setup.harness.api.script {
            $0.claimNextJob = { key in .completed(claim, key: key.value, command: .claimJob) }
            $0.submitJobResult = { _, _, key in .completed(nil, key: key.value, command: .submitJobResult) }
        }
        let runner = try setup.loop(test)
        setup.harness.next([.init(kind: .job)], then: runner)
        #expect(await runToEnd(runner) == 0)

        let submits = setup.harness.calls(.submitJobResult)
        #expect(submits.count == 1)
        #expect(submits.first?.body?["result"] == .object([
            "recommended_choice": .string("raise_cap"), "reason": .string("The stand-in recommends it.")]))
        #expect(setup.harness.operations.filter { ![.getNext, .declareCapabilities].contains($0) }
            == [.claimNextJob, .submitJobResult])
        let runs = try setup.tools.calls().filter { $0.tool == test.tool }
        #expect(runs.count == 1)
        #expect(runs.first.map {
            URL(fileURLWithPath: $0.cwd).lastPathComponent.hasPrefix("leverage-recommendation-")
        } == true)
        try setup.expectNothingLeft()
    }
}
