import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

// Each driver against its stand-in tool (PV-7): arguments exactly as PV-2,
// the account variable set, no Leverage token in the tool's environment, a
// signed-out stand-in is a failure.
@Suite("Drivers against the stand-ins", .timeLimit(.minutes(Patience.minutes(2))))
struct DriverTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let tool: String
        let provider: String
        let accountVariable: String?
        let tokens: Int
        var testDescription: String { tool }
    }

    /// The process driver of a run: inside its isolated driver on a harness
    /// with reply isolation (Claude Code, Codex, opencode), or on its own on
    /// one without (Antigravity, Grok).
    static func process(of driver: any ToolDriver) -> ProcessToolDriver? {
        (driver as? IsolatedProcessToolDriver)?.process ?? driver as? ProcessToolDriver
    }

    static let cases = [
        Case(tool: "claude", provider: "claude", accountVariable: "CLAUDE_CONFIG_DIR", tokens: 150),
        Case(tool: "codex", provider: "codex", accountVariable: "CODEX_HOME", tokens: 240),
        Case(tool: "agy", provider: "gemini", accountVariable: "HOME", tokens: 110),
        Case(tool: "grok", provider: "grok", accountVariable: "GROK_HOME", tokens: 85),
    ]

    static let fakeSeatToken = "lvs_made_up_seat_token_never_for_a_tool"
    static let fakeHelperToken = "lvh_made_up_helper_token_never_for_a_tool"

    final class Setup: Sendable {
        let folder: TemporaryFolder
        let tools: StandInTools
        let account: URL
        let work: URL

        init() throws {
            folder = try TemporaryFolder(prefix: "leverage-drivers")
            tools = try StandIns.copy(into: folder.url)
            account = try folder.folder("account")
            work = try folder.folder("work")
        }

        func environment(_ test: Case, model: String? = "model-x", effort: String? = "high", timeout: Int = 120)
            -> [String: String] {
            var values = [
                "LEVERAGE_SEAT_TOKEN": DriverTests.fakeSeatToken,
                "LEVERAGE_HELPER_TOKEN": DriverTests.fakeHelperToken,
                "LEVERAGE_SEAT_ROLE": "builder",
                "LEVERAGE_PROVIDER": test.provider,
                "LEVERAGE_TOOL_PATH": tools.tool(test.tool).path,
                "LEVERAGE_TOOL_DIR": tools.bin.path,
                "LEVERAGE_SUPPORT_DIR": folder.path("support").path,
                "LEVERAGE_TOOL_TIMEOUT_SECONDS": String(timeout),
                "HOME": folder.url.path,
                "TMPDIR": folder.url.path,
                "LANG": "en_US.UTF-8",
                "USER": "standin",
                "FOO": "not for the tool",
            ]
            if test.accountVariable != nil { values["LEVERAGE_SETTINGS_DIR"] = account.path }
            if let model { values["LEVERAGE_MODEL"] = model }
            if let effort { values["LEVERAGE_EFFORT"] = effort }
            return values
        }

        func driver(_ test: Case, model: String? = "model-x", effort: String? = "high", timeout: Int = 120) throws
            -> any ToolDriver {
            try RunDrivers.driver(
                for: RunConfiguration(environment: environment(test, model: model, effort: effort, timeout: timeout)))
        }

        func signIn(_ test: Case) throws {
            try tools.signIn(test.tool, accountFolder: test.accountVariable == nil ? nil : account)
        }

        func lastCall() throws -> StandInCall {
            try #require(try tools.calls().last)
        }
    }

    static let buildPrompt = "Do criterion 1 now. End with LEVERAGE-EVIDENCE: <where> or LEVERAGE-CANNOT: <why>."
    static let reviewPrompt = "Check criterion 1 and criterion 2. Answer LEVERAGE-CRITERION <n>: PASS or FAIL."

    /// PV-2, as the arguments after the program; `<file>` stands for
    /// Codex's output file.
    static func expectedArguments(_ test: Case, _ purpose: ToolPurpose, prompt: String, folder: String) -> [String] {
        switch (test.tool, purpose) {
        case ("claude", .check):
            return ["-p", prompt, "--output-format", "json", "--no-session-persistence", "--permission-mode",
                    "dontAsk", "--strict-mcp-config", "--setting-sources", "user", "--tools", ""]
        case ("claude", .inspect):
            return ["-p", prompt, "--output-format", "json", "--no-session-persistence", "--permission-mode",
                    "dontAsk", "--strict-mcp-config", "--restricted", "--disable-slash-commands", "--tools", "Read,Glob,Grep",
                    "--model", "model-x", "--effort", "high"]
        case ("claude", .review):
            return ["-p", prompt, "--output-format", "json", "--no-session-persistence", "--permission-mode",
                    "dontAsk", "--strict-mcp-config", "--setting-sources", "user", "--model", "model-x",
                    "--effort", "high"]
        case ("claude", .build):
            return ["-p", prompt, "--output-format", "json", "--no-session-persistence", "--permission-mode",
                    "acceptEdits", "--strict-mcp-config", "--setting-sources", "user", "--model", "model-x",
                    "--effort", "high"]
        case ("codex", .check):
            return ["exec", prompt, "--json", "--sandbox", "read-only", "--skip-git-repo-check", "--ephemeral",
                    "-C", folder, "-o", "<file>"]
        case ("codex", .review), ("codex", .inspect):
            return ["exec", prompt, "--json", "--sandbox", "read-only", "--skip-git-repo-check", "--ephemeral",
                    "-C", folder, "-o", "<file>", "-m", "model-x"]
        case ("codex", .build):
            return ["exec", prompt, "--json", "--sandbox", "workspace-write", "--skip-git-repo-check",
                    "--ephemeral", "-C", folder, "-o", "<file>", "-m", "model-x"]
        case ("agy", .check):
            return ["-p", prompt, "--output-format", "json", "--print-timeout", "120s"]
        case ("agy", .review), ("agy", .inspect):
            return ["-p", prompt, "--output-format", "json", "--print-timeout", "120s", "--mode", "plan",
                    "--model", "model-x", "--effort", "high"]
        case ("agy", .build):
            return ["-p", prompt, "--output-format", "json", "--print-timeout", "120s", "--mode", "accept-edits",
                    "--model", "model-x", "--effort", "high"]
        case ("grok", .check):
            return ["-p", prompt, "--cwd", folder, "--output-format", "json"]
        case ("grok", .review), ("grok", .inspect):
            return ["-p", prompt, "--cwd", folder, "--output-format", "json", "--permission-mode", "plan",
                    "-m", "model-x"]
        case ("grok", .build):
            return ["-p", prompt, "--cwd", folder, "--output-format", "json", "--permission-mode", "acceptEdits",
                    "-m", "model-x"]
        default:
            return []
        }
    }

    /// Codex's output file is a fresh path each run: compared as `<file>`.
    static func normalised(_ argv: [String]) -> [String] {
        guard let index = argv.firstIndex(of: "-o"), index + 1 < argv.count else { return argv }
        var copy = argv
        copy[index + 1] = "<file>"
        return copy
    }

    @Test("a Grok run that fails in a way no rule names leaves the note \"Grok stopped: <exit code>\"")
    func grokStoppedNote() async throws {
        let test = try #require(Self.cases.first { $0.tool == "grok" })
        let setup = try Setup()
        try setup.signIn(test)
        try setup.tools.write(scenario: StandInScenario(directives: [
            .reply("grok/run-unrecognised.json", tool: "grok", account: setup.account, onPrompt: 1),
        ]))
        let driver = try setup.driver(test)
        let run = try await driver.execute(prompt: Self.buildPrompt, in: setup.work, purpose: .build)
        guard case .failed(.exited(3), _) = run else {
            Issue.record("expected the run to fail with exit 3, got \(run)")
            return
        }
        let notes = try #require(driver.transcript(of: run)).entries.filter { $0.kind == .note }.map(\.text)
        #expect(notes.contains("Grok stopped: 3"))
    }

    @Test("the arguments of a build, a review and the answering check are exactly PV-2's",
          arguments: cases, [ToolPurpose.build, .review, .check, .inspect])
    func arguments(test: Case, purpose: ToolPurpose) async throws {
        let setup = try Setup()
        try setup.signIn(test)
        let prompt = purpose == .review ? Self.reviewPrompt : (purpose == .build ? Self.buildPrompt : Prompts.ready)
        _ = try await setup.driver(test).run(prompt: prompt, in: setup.work, purpose: purpose)

        let call = try setup.lastCall()
        #expect(call.tool == test.tool)
        #expect(Self.normalised(call.argv) == Self.expectedArguments(test, purpose, prompt: prompt,
                                                                     folder: setup.work.path))
        #expect(call.cwd == setup.work.path)
        if let index = call.argv.firstIndex(of: "-o") {
            let file = call.argv[index + 1]
            #expect(file.hasPrefix("/"))
            #expect(!file.hasPrefix(setup.work.path))
            #expect(!FileManager.default.fileExists(atPath: file), "the output file is removed after the run")
        }
    }

    @Test("with no model and no effort, neither is passed", arguments: cases)
    func noModel(test: Case) async throws {
        let setup = try Setup()
        try setup.signIn(test)
        _ = try await setup.driver(test, model: nil, effort: nil)
            .run(prompt: Self.buildPrompt, in: setup.work, purpose: .build)
        let argv = try setup.lastCall().argv
        for flag in ["--model", "-m", "--effort"] {
            #expect(!argv.contains(flag))
        }
    }

    @Test("a seat's effort reaches the tool exactly for the providers the catalog says take one", arguments: cases)
    func effortMatchesCatalog(test: Case) async throws {
        let setup = try Setup()
        try setup.signIn(test)
        _ = try await setup.driver(test, effort: "made-up-effort")
            .run(prompt: Self.buildPrompt, in: setup.work, purpose: .build)
        let provider = try #require(Provider(rawValue: test.provider))
        #expect(try setup.lastCall().argv.contains("made-up-effort") == (ModelCatalog.entry(for: provider)?.nativeEffort.value == true))
    }

    @Test("the tool's environment: the allow-list, the account variable, no Leverage token", arguments: cases)
    func environment(test: Case) async throws {
        let setup = try Setup()
        try setup.signIn(test)
        _ = try await setup.driver(test).run(prompt: Self.buildPrompt, in: setup.work, purpose: .build)

        let env = try setup.lastCall().env
        #expect(env.keys.allSatisfy { !$0.hasPrefix("LEVERAGE_") })
        #expect(!env.values.contains { $0.contains(Self.fakeSeatToken) || $0.contains(Self.fakeHelperToken) })
        #expect(env["FOO"] == nil)
        #expect(env["PATH"] == "\(setup.tools.bin.path):/usr/bin:/bin")
        #expect(env["HOME"] == (test.accountVariable == "HOME" ? setup.account.path : setup.folder.url.path))
        #expect(env["LANG"] == "en_US.UTF-8")
        if let variable = test.accountVariable {
            #expect(env[variable] == setup.account.path)
        }
        for other in ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "GROK_HOME"] where other != test.accountVariable {
            #expect(env[other] == nil)
        }
        #expect((env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1") == (test.tool == "agy"))
        #expect((env["USER"] != nil) == (test.tool == "claude"), "only Claude's allow-list has USER")
    }

    @Test("a build's answer is read from the tool's output, with its tokens", arguments: cases)
    func buildAnswer(test: Case) async throws {
        let setup = try Setup()
        try setup.signIn(test)
        let answer = try await setup.driver(test).run(prompt: Self.buildPrompt, in: setup.work, purpose: .build)

        #expect(AnswerParser.builder(answer.text) == .evidence("criterion-1.txt in \(setup.work.path)"))
        #expect(answer.usage.tokens == test.tokens)
        #expect(FileManager.default.fileExists(atPath: setup.work.appendingPathComponent("criterion-1.txt").path))
        // What the run's transcript keeps of the output (FR-200): the
        // agent's answer, and the thread id where the stand-in names one.
        let transcript = try #require(answer.transcript)
        #expect(transcript.entries.contains { $0.kind == .agent && $0.text.contains("LEVERAGE-EVIDENCE") })
        let thread = ["claude": "standin-session", "codex": "standin-thread", "agy": "standin-conversation", "grok": "standin-session"][test.tool]
        #expect(transcript.threadID == thread)
    }

    @Test("a review's answer is read from the tool's output", arguments: cases)
    func reviewAnswer(test: Case) async throws {
        let setup = try Setup()
        try setup.signIn(test)
        try setup.tools.write(scenario: StandInScenario(reviews: [.init(fail: [2], notes: "Two is off.")]))
        let answer = try await setup.driver(test).run(prompt: Self.reviewPrompt, in: setup.work, purpose: .review)

        #expect(AnswerParser.reviewer(answer.text, expecting: [1, 2]) == ReviewAnswer(failed: [2], notes: "Two is off."))
    }

    @Test("a signed-out stand-in is a failure", arguments: cases)
    func signedOut(test: Case) async throws {
        let setup = try Setup()
        await #expect(throws: ToolFailure.self) {
            _ = try await setup.driver(test).run(prompt: Self.buildPrompt, in: setup.work, purpose: .build)
        }
    }

    @Test("a run past its time limit is a timeout")
    func timeLimit() async throws {
        let setup = try Setup()
        let test = Self.cases[0]
        try setup.signIn(test)
        try setup.tools.write(scenario: StandInScenario(gateFile: "never-opened"))
        await #expect(throws: ToolFailure.timedOut) {
            _ = try await setup.driver(test, timeout: 1).run(prompt: Self.reviewPrompt, in: setup.work, purpose: .review)
        }
    }

    @Test("cancelling a run ends the tool at once")
    func cancelled() async throws {
        let setup = try Setup()
        let test = Self.cases[1]
        try setup.signIn(test)
        try setup.tools.write(scenario: StandInScenario(gateFile: "never-opened"))
        let driver = try setup.driver(test)
        let work = setup.work
        let run = Task { try await driver.run(prompt: Self.reviewPrompt, in: work, purpose: .review) }
        #expect(await eventually { ((try? setup.tools.calls()) ?? []).count == 1 })
        let started = ContinuousClock.now
        run.cancel()
        let result = await run.result
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(throws: CancellationError.self) { try result.get() }
    }

    // MARK: A job's check run (milestone 4, plan section 2.2, RD-33, RD-34)

    /// What only a build or a review passes: an editing or planning mode.
    static let forbidden = ["--mode", "plan", "acceptEdits", "accept-edits", "workspace-write"]

    /// The merged check arguments, with the job's time limit where the tool
    /// takes one (`agy --print-timeout`).
    static func checkArguments(_ test: Case, prompt: String, folder: String, seconds: Int) -> [String] {
        expectedArguments(test, .check, prompt: prompt, folder: folder)
            .map { $0 == "120s" ? "\(seconds)s" : $0 }
    }

    @Test("a job's check run has the merged check arguments and the job's time limit; never a mode that edits or plans, Gemini's --mode plan included (§0.1 facts 15, 27)", arguments: cases)
    func jobCheckArguments(test: Case) async throws {
        let setup = try Setup()
        try setup.signIn(test)
        let request = ToolRunRequest(
            prompt: Prompts.ready, folder: setup.work, purpose: .check, timeLimitSeconds: 45, seatModel: false)
        _ = try await setup.driver(test).execute(request)
        let argv = Self.normalised(try setup.lastCall().argv)
        #expect(argv == Self.checkArguments(test, prompt: Prompts.ready, folder: setup.work.path, seconds: 45))
        #expect(!argv.contains { Self.forbidden.contains($0) })
    }

    @Test("a job's check run passes the seat's model and effort when they are set, and nothing else changes",
          arguments: cases)
    func jobCheckModel(test: Case) async throws {
        let setup = try Setup()
        try setup.signIn(test)
        let request = ToolRunRequest(
            prompt: Prompts.ready, folder: setup.work, purpose: .check, timeLimitSeconds: 45, seatModel: true)
        _ = try await setup.driver(test, model: "model-x", effort: "high").execute(request)
        let argv = Self.normalised(try setup.lastCall().argv)
        let base = Self.checkArguments(test, prompt: Prompts.ready, folder: setup.work.path, seconds: 45)
        #expect(Array(argv.prefix(base.count)) == base)
        let provider = try #require(Provider(rawValue: test.provider))
        let modelFlag = ["claude": "--model", "agy": "--model"][test.tool] ?? "-m"
        var extra = [modelFlag, "model-x"]
        if (ModelCatalog.entry(for: provider)?.nativeEffort.value == true) { extra += ["--effort", "high"] }
        #expect(Array(argv.dropFirst(base.count)) == extra)
        #expect(!argv.contains { Self.forbidden.contains($0) })
        // The probe's answering check never takes the seat's model.
        _ = try await setup.driver(test, model: "model-x", effort: "high")
            .run(prompt: Prompts.ready, in: setup.work, purpose: .check)
        #expect(Self.normalised(try setup.lastCall().argv)
            == Self.expectedArguments(test, .check, prompt: Prompts.ready, folder: setup.work.path))
    }

    @Test("a job's time limit ends the tool, and never lengthens the configuration's")
    func jobTimeLimit() async throws {
        let setup = try Setup()
        let test = Self.cases[0]
        try setup.signIn(test)
        try setup.tools.write(scenario: StandInScenario(gateFile: "never-opened"))
        let started = ContinuousClock.now
        let ran = try await setup.driver(test, timeout: 30).execute(ToolRunRequest(
            prompt: Self.reviewPrompt, folder: setup.work, purpose: .check, timeLimitSeconds: 1))
        guard case .failed(.timedOut, _) = ran else {
            Issue.record("expected the run to time out, got \(ran)")
            return
        }
        #expect(ContinuousClock.now - started < .seconds(15), "the job's one second, not the configuration's 30")
        // A job's limit longer than the configuration's is the configuration's.
        let gemini = Self.cases[2]
        try setup.signIn(gemini)
        let answered = try await setup.driver(gemini, timeout: 60).execute(ToolRunRequest(
            prompt: Prompts.ready, folder: setup.work, purpose: .check, timeLimitSeconds: 600))
        guard case .answered(let answer) = answered else {
            Issue.record("expected an answer, got \(answered)")
            return
        }
        #expect(answer.text == "ready\n")
        #expect(answer.usage == RunUsage(inputTokens: 90, outputTokens: 20))
        #expect(gemini.tokens == 110)
        let argv = try setup.lastCall().argv
        let index = try #require(argv.firstIndex(of: "--print-timeout"))
        #expect(argv.dropFirst(index + 1).first == "60s")
    }

    // A tool gets its prompt as one argument, and the Mac starts no program
    // whose arguments pass 1 MiB: every run refuses a longer prompt itself.
    @Test("a prompt over the byte limit starts no tool, for a build, a review and a check",
          arguments: [ToolPurpose.build, .review, .check])
    func promptOverTheLimit(purpose: ToolPurpose) async throws {
        let setup = try Setup()
        let test = Self.cases[0]
        try setup.signIn(test)
        // Two bytes a character: the limit counts bytes, not characters.
        let prompt = String(repeating: "é", count: JobToolRun.promptByteLimit / 2 + 1)
        let ran = try await setup.driver(test).execute(prompt: prompt, in: setup.work, purpose: purpose)

        guard case .failed(.couldNotStart(let reason), nil) = ran else {
            Issue.record("expected the run not to start, got \(ran)")
            return
        }
        #expect(reason.contains("\(JobToolRun.promptByteLimit + 2) bytes"))
        #expect(reason.contains("\(JobToolRun.promptByteLimit)"))
        #expect(try setup.tools.calls().isEmpty, "the stand-in was never started")
    }

    // The 512 KiB limit is the runner's own. The kernel may hold less in one
    // argument: Linux caps it at MAX_ARG_STRLEN, 32 pages including the
    // terminating NUL (131,071 bytes on 4 KiB pages), and the process driver
    // passes the prompt as one argument for Claude Code, Codex, Antigravity
    // and Grok. Only opencode reads its prompt on standard input. macOS has
    // no such per-argument cap below the runner's. Linux also caps the total
    // of arguments and environment at a quarter of the stack limit (at most
    // 6 MiB, at least 128 KiB). The runner runs on Linux in the end-to-end
    // job and in the made-up provider job, whose prompts are short.
    /// The longest single argument this system starts a program with, or nil
    /// where only the total of arguments and environment is limited (macOS).
    private static let longestArgument: Int? = {
        #if os(Linux)
        return 32 * sysconf(Int32(_SC_PAGESIZE)) - 1
        #else
        return nil
        #endif
    }()

    /// What a prompt may leave of the total budget for the environment, the
    /// other arguments and the pointers to them.
    private static let totalHeadroom = 64 * 1024

    /// The total of arguments and environment this system starts a program
    /// with, or nil where it is not limited below the runner's limit (macOS).
    private static let totalBudget: Int? = {
        #if os(Linux)
        var stack = rlimit()
        getrlimit(__rlimit_resource_t(RLIMIT_STACK.rawValue), &stack)
        let quarter = stack.rlim_cur == UInt.max ? Int.max : Int(clamping: stack.rlim_cur / 4)
        return max(min(6 * 1024 * 1024, quarter), 128 * 1024)
        #else
        return nil
        #endif
    }()

    /// Whether a prompt of the runner's whole limit can be an argument here.
    private static let argumentHoldsTheLimit =
        (longestArgument ?? .max) >= JobToolRun.promptByteLimit
        && (totalBudget ?? .max) >= JobToolRun.promptByteLimit + totalHeadroom

    /// Whether the per-argument cap is the binding limit and below the
    /// runner's: the total budget is then roomy enough to test it exactly.
    private static let argumentCapIsBinding =
        (longestArgument ?? .max) < JobToolRun.promptByteLimit
        && (totalBudget ?? .max) >= (longestArgument ?? .max) + totalHeadroom

    @Test("a prompt of exactly the byte limit starts the tool",
          .enabled(if: argumentHoldsTheLimit, "this system's one-argument or total cap is below the runner's limit"))
    func promptAtTheLimit() async throws {
        let setup = try Setup()
        let test = Self.cases[0]
        try setup.signIn(test)
        let prompt = String(repeating: "d", count: JobToolRun.promptByteLimit)
        _ = try await setup.driver(test).execute(prompt: prompt, in: setup.work, purpose: .check)

        #expect(try setup.tools.calls().count == 1)
    }

    @Test("where the kernel's one-argument cap is under the limit, its last length starts the tool and the next is E2BIG",
          .enabled(if: argumentCapIsBinding, "the one-argument cap is not the binding limit here (macOS, large pages, or a small stack limit makes the total budget bind)"))
    func promptAtTheKernelArgumentLimit() async throws {
        let longest = try #require(Self.longestArgument)
        let test = Self.cases[0]

        let accepted = try Setup()
        try accepted.signIn(test)
        _ = try await accepted.driver(test).execute(
            prompt: String(repeating: "d", count: longest), in: accepted.work, purpose: .check)
        #expect(try accepted.tools.calls().count == 1, "the longest argument starts the tool")

        let refused = try Setup()
        try refused.signIn(test)
        let ran = try await refused.driver(test).execute(
            prompt: String(repeating: "d", count: longest + 1), in: refused.work, purpose: .check)
        guard case .failed(.couldNotStart(let reason), nil) = ran else {
            Issue.record("expected the run not to start, got \(ran)")
            return
        }
        // 7 is E2BIG on Linux.
        #expect(reason.hasSuffix("failed with 7"), "\(reason)")
        #expect(try refused.tools.calls().isEmpty)
    }

    @Test("each login's run is given the translation of the harness that runs it")
    func translations() throws {
        let setup = try Setup()
        let expected: [String: any HarnessTranslation.Type] = [
            "claude": ClaudeCodeTranslation.self, "codex": CodexTranslation.self, "gemini": AgyTranslation.self,
            "grok": GrokTranslation.self,
        ]
        for test in Self.cases {
            let run = try RunConfiguration(environment: setup.environment(test))
            let driver = try #require(Self.process(of: try RunDrivers.driver(for: run)))
            let type = try #require(expected[test.provider], "\(test.provider)")
            #expect(Swift.type(of: driver.translation) == type, "\(test.provider)")
        }
    }
}

// What each harness's translation makes of a tool's output: untrusted text of a
// run that exited 0.
@Suite("Reading a tool's output")
struct OutputReadingTests {
    static let reconnected = Data("""
        {"type":"thread.started","thread_id":"made-up-thread"}
        {"type":"turn.started"}
        {"type":"error","message":"Reconnecting... 1/5 (unexpected status 429 Too Many Requests)"}
        {"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}
        """.utf8)

    @Test("a Codex run that reconnected and then completed is an answer")
    func codexReconnected() throws {
        let answer = try CodexTranslation().read(standardOutput: Self.reconnected, outputFile: Data("ready".utf8))
        #expect(answer == ToolAnswer(text: "ready", usage: RunUsage(inputTokens: 1, outputTokens: 1)))
    }

    @Test("a Codex run with a failed turn is a reported error")
    func codexTurnFailed() {
        let output = Data("""
            {"type":"turn.started"}
            {"type":"error","message":"made-up failure"}
            {"type":"turn.failed","error":{"message":"made-up failure"}}
            """.utf8)
        #expect(throws: ToolFailure.reportedError) {
            _ = try CodexTranslation().read(standardOutput: output, outputFile: Data("ready".utf8))
        }
    }

    @Test("a Codex run with no output file is unreadable")
    func codexNoOutputFile() {
        #expect(throws: ToolFailure.unreadableOutput) {
            _ = try CodexTranslation().read(standardOutput: Self.reconnected, outputFile: nil)
        }
    }

    // A tool's usage figures are untrusted: one that is no believable count
    // is read as 0 and never ends the runner.

    static func json(_ text: String) -> Any? {
        HarnessTranslations.object(Data("{\"value\":\(text)}".utf8))?["value"]
    }

    @Test("a usage figure that is a whole number of a believable size is read", arguments: [
        ("0", 0), ("150", 150), ("150.0", 150), ("9000000000000000", 9_000_000_000_000_000),
    ])
    func believableCount(text: String, expected: Int) {
        #expect(HarnessTranslations.count(Self.json(text)) == expected)
    }

    @Test("a usage figure out of range, negative, fractional or no number is 0", arguments: [
        "1e30", "-1e30", "10000000000000000000", "9223372036854775807", "9000000000000001", "-5", "1.5",
        "\"12\"", "null", "[1]",
    ])
    func unbelievableCount(text: String) {
        #expect(HarnessTranslations.count(Self.json(text)) == 0)
    }

    @Test("token sums stop at the largest whole number instead of overflowing")
    func saturatingSum() {
        #expect(HarnessTranslations.sum(2, 3) == 5)
        #expect(HarnessTranslations.sum(Int.max, 1) == Int.max)
        #expect(HarnessTranslations.sum(Int.max - 1, Int.max) == Int.max)
    }

    static let hugeUsage = [
        #"{"input_tokens":1e30,"output_tokens":7}"#,
        #"{"input_tokens":9223372036854775807,"output_tokens":7}"#,
        #"{"input_tokens":10000000000000000000,"output_tokens":7}"#,
    ]

    @Test("a usage figure out of range in a tool's answer costs the figure, not the answer", arguments: hugeUsage)
    func hugeUsageIsAnAnswer(usage: String) throws {
        let claude = Data(#"{"type":"result","is_error":false,"result":"ready","usage":\#(usage)}"#.utf8)
        #expect(try ClaudeCodeTranslation().read(standardOutput: claude, outputFile: nil)
            == ToolAnswer(text: "ready", usage: RunUsage(outputTokens: 7)))
        let agy = Data(#"{"status":"SUCCESS","response":"ready","usage":\#(usage)}"#.utf8)
        #expect(try AgyTranslation().read(standardOutput: agy, outputFile: nil)
            == ToolAnswer(text: "ready", usage: RunUsage(outputTokens: 7)))
        let codex = Data(#"{"type":"turn.completed","usage":\#(usage)}"#.utf8)
        #expect(try CodexTranslation().read(standardOutput: codex, outputFile: Data("ready".utf8))
            == ToolAnswer(text: "ready", usage: RunUsage(outputTokens: 7)))
    }

    @Test("Codex's turns never add up past the largest whole number")
    func codexManyTurns() throws {
        let turn = #"{"type":"turn.completed","usage":{"input_tokens":9000000000000000,"output_tokens":9000000000000000}}"#
        let output = Data(Array(repeating: turn, count: 600).joined(separator: "\n").utf8)
        #expect(try CodexTranslation().read(standardOutput: output, outputFile: Data("ready".utf8)).usage.tokens == Int.max)
    }
}

@Suite("Probe", .timeLimit(.minutes(Patience.minutes(1))))
struct ProbeTests {
    @Test("the probe runs the test prompt once and exits 0 when the tool answers ready")
    func ready() async throws {
        let setup = try DriverTests.Setup()
        let test = DriverTests.cases[0]
        try setup.signIn(test)
        let code = await Probe.run(
            environment: setup.environment(test), log: Log(component: "probe-test", write: { _ in }))
        #expect(code == 0)
        let call = try setup.lastCall()
        #expect(call.argv.dropFirst().first == Prompts.ready)
        #expect(call.argv.contains("--tools"))
        #expect(call.cwd != setup.work.path)
    }

    @Test("the probe exits 1 when the tool is signed out, or the configuration is incomplete")
    func notReady() async throws {
        let setup = try DriverTests.Setup()
        let test = DriverTests.cases[1]
        let log = Log(component: "probe-test", write: { _ in })
        #expect(await Probe.run(environment: setup.environment(test), log: log) == 1)
        var incomplete = setup.environment(test)
        incomplete["LEVERAGE_TOOL_PATH"] = nil
        #expect(await Probe.run(environment: incomplete, log: log) == 1)
    }

    @Test("the probe's tool run is limited to 120 seconds unless the environment says otherwise")
    func probeLimit() async throws {
        let setup = try DriverTests.Setup()
        let test = DriverTests.cases[2]
        try setup.signIn(test)
        var environment = setup.environment(test)
        environment["LEVERAGE_TOOL_TIMEOUT_SECONDS"] = nil
        #expect(await Probe.run(environment: environment, log: Log(component: "probe-test", write: { _ in })) == 0)
        #expect(try setup.lastCall().argv.suffix(2) == ["--print-timeout", "120s"])
    }

    @Test("the probe's log never carries the tool's output")
    func quiet() async throws {
        let setup = try DriverTests.Setup()
        let test = DriverTests.cases[0]
        try setup.signIn(test)
        let lines = LockedLines()
        _ = await Probe.run(environment: setup.environment(test), log: Log(component: "probe-test", write: lines.add))
        #expect(!lines.all.contains { $0.contains(StandIns.statusEmail) || $0.contains("ready\"") })
    }

    @Test("harness failureDetail extracts each harness's error and falls back cleanly")
    func harnessFailureDetails() {
        func record(exitCode: Int32 = 1, stdout: String = "", stderr: String = "") -> ToolRunRecord {
            ToolRunRecord(
                termination: .exited(exitCode), standardOutput: Data(stdout.utf8), standardError: Data(stderr.utf8))
        }

        // Codex: turn.failed -> error / item.completed error -> default (stderr then stdout).
        let codex = CodexTranslation()
        let codexBoth = """
        {"type":"error","message":"reconnecting"}
        {"type":"turn.failed","error":{"message":"usage limit reached"}}
        """
        #expect(codex.failureDetail(record(stdout: codexBoth, stderr: "stderr noise")) == "usage limit reached")
        let codexItemErr = """
        {"type":"error","message":"early"}
        {"type":"item.completed","item":{"type":"error","message":"model unavailable"}}
        """
        #expect(codex.failureDetail(record(stdout: codexItemErr)) == "model unavailable")
        #expect(codex.failureDetail(record(stderr: "banner\nauth missing\n")) == "auth missing")

        // Claude: is_error result -> default.
        let claude = ClaudeCodeTranslation()
        let claudeErr = #"{"type":"result","is_error":true,"result":"credit balance too low"}"#
        #expect(claude.failureDetail(record(stdout: claudeErr, stderr: "ignored stderr")) == "credit balance too low")
        #expect(claude.failureDetail(record(stdout: #"{"type":"result","is_error":false,"result":"ok"}"#,
                                           stderr: "cli crashed")) == "cli crashed")

        // Agy: specific policy/no-access diagnostic -> generic eligibility error -> JSON error -> stderr -> default.
        let agy = AgyTranslation()
        #expect(agy.failureDetail(record(stdout: #"{"status":"FAILED","error":"auth expired"}"#)) == "auth expired")
        #expect(agy.failureDetail(record(
            stdout: #"{"status":"ERROR","error":"Personal plans are not allowed for this Google Account."}"#))
            == "Personal plans are not allowed for this Google Account.")
        #expect(agy.failureDetail(record(
            stdout: #"{"status":"ERROR","error":"authentication failed or timed out"}"#,
            stderr: "Error: Personal plans are not allowed for this Google Account.\nerror: authentication failed or timed out\n"))
            == "Error: Personal plans are not allowed for this Google Account.")
        #expect(agy.failureDetail(record(
            stdout: #"{"status":"ERROR","error":"Eligibility check failed"}"#,
            stderr: "Error: Personal plans are not allowed for this Google Account.\nerror: authentication failed or timed out\n"))
            == "Error: Personal plans are not allowed for this Google Account.")
        for policyMessage in [
            "Personal plans are disabled by administrator policy.",
            "Consumer account sign-in is disabled by administrator policy.",
            "Personal plans are not available for enterprise SSO sign-in.",
            "An enterprise license is required by administrator policy.",
            "Stored plan is not permitted by administrator policy.",
        ] {
            #expect(agy.failureDetail(record(
                stdout: #"{"status":"ERROR","error":"\#(policyMessage)"}"#))
                == policyMessage)
            #expect(agy.failureDetail(record(
                stdout: #"{"status":"ERROR","error":"Eligibility check failed"}"#,
                stderr: "Error: \(policyMessage)\nerror: authentication failed or timed out\n"))
                == "Error: \(policyMessage)")
        }
        #expect(agy.failureDetail(record(
            stdout: #"{"status":"ERROR","error":"Eligibility check failed"}"#,
            stderr: "debug detail"))
            == "Eligibility check failed")
        #expect(agy.failureDetail(record(
            stdout: #"{"status":"ERROR","error":"This Google Account doesn't have access to Antigravity"}"#))
            == "This Google Account doesn't have access to Antigravity")
        #expect(agy.failureDetail(record(stdout: #"{"status":"SUCCESS"}"#, stderr: "signal noise")) == "signal noise")

        // Grok: JSON error message -> stderr -> stdout.
        let grok = GrokTranslation()
        #expect(grok.failureDetail(record(stdout: #"{"type":"error","message":"xAI quota exhausted"}"#))
            == "xAI quota exhausted")
        #expect(grok.failureDetail(record(stderr: "warn\nbad proxy\n")) == "bad proxy")
        #expect(grok.failureDetail(record(stdout: "You are not authenticated.")) == "You are not authenticated.")

        // OpenCode default: last non-empty stderr else stdout.
        let opencode = OpenCodeTranslation(provider: .openrouter)
        #expect(opencode.failureDetail(record(stdout: "out", stderr: "err1\nerr2\n ")) == "err2")
        #expect(opencode.failureDetail(record(stdout: "out1\nout2\n")) == "out2")
    }

    @Test("failed and non-ready probes emit one sanitized JSON error line to stdout and log nothing")
    func failedProbeEmitsRedactedErrorLine() async throws {
        let setup = try DriverTests.Setup()
        let test = DriverTests.cases[1] // codex
        try setup.tools.write(scenario: StandInScenario(directives: [
            .reply("codex/run-failed.json", tool: "codex", account: setup.account, onPrompt: 1),
        ]))
        let logs = LockedLines()
        let output = LockedLines()

        let code = await Probe.run(
            environment: setup.environment(test),
            log: Log(component: "probe-test", write: logs.add),
            write: output.add)

        #expect(code == 1)
        let lines = output.all.joined().split(whereSeparator: \.isNewline).map(String.init)
        #expect(lines.count == 1)
        let decoded = try JSONDecoder().decode([String: String].self, from: Data(lines[0].utf8))
        let errorText = try #require(decoded["error"])
        #expect(!errorText.isEmpty)
        #expect(!errorText.contains(setup.folder.url.path))
        #expect(!errorText.contains(setup.account.path))
        #expect(!logs.all.contains { $0.contains(errorText) })

        // Non-ready answer: exits 1, redacts secrets/emails/paths from answer text, logs nothing of output.
        let agy = DriverTests.cases[2] // agy / gemini
        let mock = setup.folder.path("mock-agy.sh")
        try Data("""
        #!/bin/sh
        printf '{"status":"SUCCESS","response":"Cannot answer in \(setup.folder.url.path) for owner@example.invalid Bearer secretBearerToken01"}\\n'
        exit 0
        """.utf8).write(to: mock)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mock.path)
        var env = setup.environment(agy)
        env["LEVERAGE_TOOL_PATH"] = mock.path
        let agyLogs = LockedLines()
        let agyOut = LockedLines()

        let agyCode = await Probe.run(
            environment: env,
            log: Log(component: "probe-test", write: agyLogs.add),
            write: agyOut.add)

        #expect(agyCode == 1)
        let agyLines = agyOut.all.joined().split(whereSeparator: \.isNewline).map(String.init)
        #expect(agyLines.count == 1)
        let agyDecoded = try JSONDecoder().decode([String: String].self, from: Data(agyLines[0].utf8))
        let agyError = try #require(agyDecoded["error"])
        #expect(agyError.contains("Cannot answer in"))
        #expect(!agyError.contains(setup.folder.url.path))
        #expect(!agyError.contains("owner@example.invalid"))
        #expect(!agyError.contains("secretBearerToken01"))
        #expect(!agyLogs.all.contains { $0.contains("Cannot answer") })
    }
}

final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var add: @Sendable (String) -> Void { { [self] line in lock.withLock { lines.append(line) } } }
    var all: [String] { lock.withLock { lines } }
}
