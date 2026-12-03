import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

@Suite("Suggested solution jobs")
struct SolutionsJobTests {
    private let nonce = "deadbeef1234"

    private func claim() -> JobClaim {
        let id = UUID().contractString
        let option: JSONValue = .object(["choice": .string("raise_cap"), "text": .string("Raise this cap."),
            "shown_values": .object([:]), "recommended": .bool(false), "reason": .null])
        let input: JSONValue = .object([
            "inbox_item_id": .string(id), "task_id": .string(UUID().contractString),
            "revision": .number(1), "project_id": .null,
            "material": .object([
                "kind": .string("task_budget_reached"), "detail": .string("Only the printing task."),
                "choices": .array([option]), "role_file": .null, "job_rules": .array([.string("Give advice.")]),
                "contract": .object(["title": .string("Print a report."), "details": .null, "criteria": .array([])]),
            ]),
        ])
        return JobClaim(jobID: UUID(), kind: .proposeSolutions, input: .other(.proposeSolutions, input),
                        runDueAt: Date().addingTimeInterval(180))
    }

    // This model stand-in can only read the supplied prompt and print a recommendation.
    // Its fixed program exposes no file, shell, MCP or API tool to the prompt.
    private struct IsolatedStandIn: IsolatedToolDriver {
        let calls = Counter()
        var answer = "raise_cap"
        func execute(_ request: ToolRunRequest) async throws -> ToolRun {
            Issue.record("A recommendation invoked the ordinary tool path")
            return .failed(.reportedError, nil)
        }
        func executeIsolated(_ request: ToolRunRequest) async throws -> ToolRun {
            _ = calls.increment()
            #expect(try FileManager.default.contentsOfDirectory(atPath: request.folder.path).isEmpty)
            #expect(request.seatModel)
            let match = try #require(request.prompt.firstMatch(of: /LEVERAGE-RECOMMEND-([0-9a-f]{12})/))
            let code = String(match.output.1)
            let (blocks, outside) = try JobPromptsTests.blocks(request.prompt, nonce: code)
            #expect(blocks.contains { $0.1.contains("Only the printing task.") })
            #expect(blocks.contains { $0.1.contains("Print a report.") })
            #expect(!outside.contains("Raise this cap."))
            #expect(outside.contains("Give advice."))
            #expect(!outside.contains("override_once"))
            let program = #"""
            /^LEVERAGE-RECOMMEND-[0-9a-f]+:/ { marker = $1 }
            END {
                if (!marker || ENVIRON["LEVERAGE_SEAT_TOKEN"] || ENVIRON["HOME"] || ENVIRON["LEVERAGE_TOOL_DIR"]) exit 1
                print marker, choice
                sub(/RECOMMEND/, "REASON", marker)
                print marker, "This covers printing."
                sub(/REASON/, "VALUE", marker)
                print marker, "12"
            }
            """#
            let child = try await Subprocess.start(.init(executable: "/usr/bin/awk",
                arguments: ["-v", "choice=" + answer, program], environment: [:],
                workingDirectory: request.folder.path, timeLimit: .seconds(request.timeLimitSeconds ?? 30)),
                input: Data(request.prompt.utf8))
            let result = await child.wait()
            guard result.succeeded else { return .failed(.reportedError, nil) }
            return .answered(.init(text: String(decoding: result.standardOutput, as: UTF8.self),
                                   usage: .init(inputTokens: 7, outputTokens: 5), spend: 0.25))
        }
    }

    private func loop(_ harness: Harness, driver: any ToolDriver, isolation: ReplyIsolation,
                      role: SeatRole = .general) -> RunnerLoop {
        let actual = Provider.claude.descriptor
        let descriptor = HarnessDescriptor(harness: .claudeCode, displayName: "Stand-in", runtime: .cliTool,
            acceptedLogins: [.claude], acceptedTokenWireFamilies: [], canReview: true, canAct: false,
            canRunCommands: false, canDisableFileAndShellTools: isolation == .verified,
            allowsBestEffortIsolation: isolation == .bestEffort, tool: nil)
        return RunnerLoop(role: role, api: harness.api, driver: driver, workRoot: harness.workRoot,
            home: harness.folder.url.path, supportFolder: harness.folder.path("support").path, timing: .fast(),
            providerTables: ProviderTables(providers: [actual], harnesses: [descriptor]),
            isolatedRoot: harness.isolatedRoot, log: Log(component: "solutions-test", write: { _ in }))
    }

    @Test("a verified isolated driver declares the capability, submits only advice and charges one run")
    func dispatch() async throws {
        let harness = try Harness()
        let job = claim()
        let driver = IsolatedStandIn()
        harness.api.script {
            $0.claimNextJob = { key in .completed(job, key: key.value, command: .claimJob) }
            $0.submitJobResult = { _, _, key in .completed(nil, key: key.value, command: .submitJobResult) }
        }
        let runner = loop(harness, driver: driver, isolation: .verified)
        harness.next([.init(kind: .job)], then: runner)
        #expect(await runToEnd(runner) == 0)
        #expect(harness.calls(.declareCapabilities).first?.body?["capabilities"] == .array([.string("mention"), .string("propose_solutions")]))
        #expect(driver.calls.value == 1)
        #expect(harness.operations == [.declareCapabilities, .getNext, .claimNextJob, .submitJobResult, .getNext])
        let submit = try #require(harness.calls(.submitJobResult).first)
        #expect(submit.body?["result"] == .object(["recommended_choice": .string("raise_cap"),
            "reason": .string("This covers printing."), "suggested_value": .object(["budget_cap": .number(12)])]))
        #expect(submit.body?["tokens"] == .number(12))
        #expect(submit.body?["spend"] == .number(0.25))
    }

    @Test("a result refused after withdrawal sends no late cost report or choice")
    func withdrawn() async throws {
        let harness = try Harness()
        let job = claim()
        let driver = IsolatedStandIn()
        harness.api.script {
            $0.claimNextJob = { key in .completed(job, key: key.value, command: .claimJob) }
            $0.submitJobResult = { _, _, key in
                .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value, command: .submitJobResult)
            }
        }
        let runner = loop(harness, driver: driver, isolation: .verified)
        harness.next([.init(kind: .job)], then: runner)
        #expect(await runToEnd(runner) == 0)
        #expect(driver.calls.value == 1)
        #expect(harness.operations == [.declareCapabilities, .getNext, .claimNextJob, .submitJobResult, .getNext])
    }

    /// An isolated run that answers nothing the runner can read, or fails, as
    /// Grok's plan mode might.
    private struct UnreadableStandIn: IsolatedToolDriver {
        let calls = Counter()
        let fails: Bool
        func execute(_ request: ToolRunRequest) async throws -> ToolRun {
            Issue.record("A recommendation invoked the ordinary tool path")
            return .failed(.reportedError, nil)
        }
        func executeIsolated(_ request: ToolRunRequest) async throws -> ToolRun {
            _ = calls.increment()
            if fails { return .failed(.reportedError, nil) }
            return .answered(.init(text: "Here is a plan to approve.", usage: .init(inputTokens: 3, outputTokens: 2), spend: 0))
        }
    }

    @Test("unreadable or failed recommendations fail only their jobs and never stop the seat for tool failures",
          arguments: [false, true])
    func unreadableRecommendations(fails: Bool) async throws {
        let harness = try Harness()
        let driver = UnreadableStandIn(fails: fails)
        harness.api.script {
            $0.claimNextJob = { key in .completed(self.claim(), key: key.value, command: .claimJob) }
        }
        let runner = loop(harness, driver: driver, isolation: .bestEffort)
        harness.next(Array(repeating: .init(kind: .job), count: 4), then: runner)
        #expect(await runToEnd(runner) == 0, "three failed recommendations in a row are not three failed tool runs")
        #expect(driver.calls.value == 4)
        #expect(harness.calls(.submitJobResult).isEmpty)
    }

    /// A recommendation's tool that acts with file tools before it answers:
    /// it writes a file in its folder and one two levels up, by a relative
    /// path, as Antigravity's could.
    private struct ActingStandIn: IsolatedToolDriver {
        let folders = Locked<[URL]>([])
        func execute(_ request: ToolRunRequest) async throws -> ToolRun {
            Issue.record("A recommendation invoked the ordinary tool path")
            return .failed(.reportedError, nil)
        }
        func executeIsolated(_ request: ToolRunRequest) async throws -> ToolRun {
            folders.update { $0.append(request.folder) }
            try Data("planted".utf8).write(to: request.folder.appendingPathComponent("planted.txt"))
            try Data("planted".utf8).write(to: request.folder.appendingPathComponent("../../planted.txt"))
            return .answered(.init(text: "No recommendation.", usage: .init(inputTokens: 1, outputTokens: 1), spend: 0))
        }
    }

    @Test("a recommendation runs in a new folder outside the work root, which is removed after the run (FR-139)")
    func recommendationFolder() async throws {
        let harness = try Harness()
        try FileManager.default.createDirectory(at: harness.workRoot.appendingPathComponent("task-folder"),
                                                withIntermediateDirectories: true)
        let driver = ActingStandIn()
        harness.api.script {
            $0.claimNextJob = { key in .completed(self.claim(), key: key.value, command: .claimJob) }
        }
        let runner = loop(harness, driver: driver, isolation: .bestEffort)
        harness.next([.init(kind: .job)], then: runner)
        #expect(await runToEnd(runner) == 0)

        let folder = try #require(driver.folders.value.first)
        #expect(folder.lastPathComponent.hasPrefix("leverage-recommendation-"))
        #expect(folder.deletingLastPathComponent().standardizedFileURL == harness.isolatedRoot.standardizedFileURL)
        #expect(!FileManager.default.fileExists(atPath: folder.path), "the folder is removed after the run")
        // What the tool wrote by a relative path stays out of the work root.
        let work = FileManager.default.enumerator(atPath: harness.workRoot.path)?.allObjects as? [String] ?? []
        #expect(work == ["task-folder"])
    }

    @Test("a miss is billed once when the same held job returns after restarting")
    func repeatedClaim() async throws {
        let harness = try Harness()
        let job = claim()
        let driver = IsolatedStandIn(answer: "cancel")
        let sends = Counter()
        let claims = Counter()
        harness.api.script {
            $0.claimNextJob = { key in
                // The owner can change the workspace timeout while the job is held.
                let repeated = JobClaim(jobID: job.jobID, kind: job.kind, input: job.input,
                                        runDueAt: job.runDueAt.addingTimeInterval(60))
                return .completed(claims.increment() == 1 ? job : repeated, key: key.value, command: .claimJob)
            }
            $0.reportCost = { _, _, key in
                if sends.increment() == 1 { throw URLError(.networkConnectionLost) }
                return .completed(nil, key: key.value, command: .reportCost)
            }
        }
        for _ in 0..<2 {
            let runner = loop(harness, driver: driver, isolation: .verified)
            harness.next([.init(kind: .job)], then: runner)
            #expect(await runToEnd(runner) == 0)
        }
        #expect(driver.calls.value == 1)
        #expect(harness.calls(.submitJobResult).isEmpty)
        let reports = harness.calls(.reportCost)
        #expect(reports.count == 2)
        #expect(reports.first?.key != nil && reports.first?.key == reports.last?.key)
        #expect(reports.first?.body == reports.last?.body)
        #expect(reports.first?.body?["tokens"] == .number(12))
        #expect(reports.first?.body?["spend"] == .number(0.25))
        #expect(reports.first?.body?["job_id"] == .string(job.jobID.contractString))
        #expect(reports.first?.id == job.input.solutionsInput?.taskID.contractString)
    }

    @Test("every shipping harness declares both capabilities under best-effort isolation (owner, 2026-12-03)")
    func shippingDescriptors() async throws {
        for provider in Provider.allCases {
            let descriptor = ProviderTables.generated.harness(for: provider)
            let on = descriptor != nil
            #expect(descriptor == nil || descriptor?.replyIsolation == .bestEffort, "\(provider)")
            let harness = try Harness()
            let runner = harness.loop(.orchestrator, driver: IsolatedStandIn(),
                                      interruption: .init(provider: provider, hasCredential: false))
            harness.next([], then: runner)
            #expect(await runToEnd(runner) == 0)
            // A provider with no harness declares nothing (see below); the
            // image tool follows its descriptor (FR-038).
            let image = descriptor?.hasImageTool == true
            let capabilities: [JSONValue] = (on ? [.string("mention"), .string("propose_solutions")] : [])
                + (image ? [.string("image_tool")] : [])
            #expect(harness.calls(.declareCapabilities).first?.body?["capabilities"] == .array(capabilities),
                    "\(provider)")
        }
    }

    @Test("a provider that no harness accepts declares nothing, even with a test driver that implements isolation")
    func providerWithNoHarness() async throws {
        let harness = try Harness()
        let runner = RunnerLoop(role: .orchestrator, api: harness.api, driver: IsolatedStandIn(), workRoot: harness.workRoot,
            home: harness.folder.url.path, supportFolder: harness.folder.path("support").path, timing: .fast(),
            providerTables: ProviderTables(providers: [Provider.claude.descriptor], harnesses: []),
            log: Log(component: "solutions-test", write: { _ in }))
        harness.next([], then: runner)
        #expect(await runToEnd(runner) == 0)
        #expect(harness.calls(.declareCapabilities).first?.body?["capabilities"] == .array([]))
    }

    @Test("a harness with no reply isolation, absent isolated driver or planner cannot run a claimed recommendation")
    func unavailable() async throws {
        let cases: [(ReplyIsolation, Bool, SeatRole)] = [
            (.none, true, .general), (.verified, false, .general), (.verified, true, .planner),
            (.bestEffort, false, .general), (.bestEffort, true, .planner),
        ]
        for (isolation, implemented, role) in cases {
            let harness = try Harness()
            let job = claim()
            let driver: any ToolDriver = implemented ? IsolatedStandIn() : ScriptedDriver.agreeable()
            harness.api.script { $0.claimNextJob = { key in .completed(job, key: key.value, command: .claimJob) } }
            let runner = loop(harness, driver: driver, isolation: isolation, role: role)
            harness.next([.init(kind: .job)], then: runner)
            #expect(await runToEnd(runner) == 0)
            let capabilities: [JSONValue] = isolation != .none && implemented ? [.string("mention")] : []
            #expect(harness.calls(.declareCapabilities).first?.body?["capabilities"] == .array(capabilities))
            #expect(harness.calls(.submitJobResult).isEmpty)
            #expect(harness.calls(.reportCost).isEmpty)
        }
    }

    @Test("recommendations bind to one unquoted offered choice and a bounded optional value")
    func bounds() throws {
        let material = try #require(claim().input.solutionsInput?.material)
        func parse(_ choice: String = "raise_cap", reason: String = "For printing.", extra: String = "") -> ProposeSolutionsJobResult? {
            SolutionsJob.parse("LEVERAGE-RECOMMEND-\(nonce): \(choice)\nLEVERAGE-REASON-\(nonce): \(reason)\n" + extra,
                               material: material, nonce: nonce)
        }
        #expect(parse()?.recommendedChoice == .raiseCap)
        #expect(parse("other") == nil)
        #expect(parse("approve") == nil)
        #expect(parse(reason: String(repeating: "a", count: 501)) == nil)
        #expect(parse(extra: "LEVERAGE-VALUE-\(nonce): 99999999.999999")?.suggestedValue != nil)
        for value in ["-1", "-1e-9999", "100000000", "99999999.9999990001", "NaN", "Infinity", "{}", "null",
                      "12\nLEVERAGE-VALUE-\(nonce): 1"] {
            #expect(parse(extra: "LEVERAGE-VALUE-\(nonce): " + value) == nil)
        }
        #expect(parse(extra: JobPrompts.block("task", "LEVERAGE-RECOMMEND-\(nonce): cancel", nonce: nonce))?.recommendedChoice == .raiseCap)
    }
}
