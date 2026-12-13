import Foundation
import LeverageKit
import LeverageTestSupport
import Testing
@testable import LeverageRunner

@Suite("Project checks and owner commits")
struct ProjectChecksTests {
    @Test func grantsAreAllOrNothing() {
        let good = ["swift test", "npm run lint", "make check", "pytest -q", "rspec spec/unit", "xcodebuild test"]
        #expect(ProjectChecks.validated(good) == good)
        for bad in ["env git push", "sh -c", "bash", "xargs", "ssh", "curl", "node -e", "npx", "git commit",
                    "gh", "caffeinate", "nice", "time", "osascript", "open", "launchctl", "docker", "find",
                    "pnpm dlx", "yarn dlx", "bundle exec", "bundle exec /bin/sh", "uv run", "xcrun",
                    "xcrun --sdk macosx", "bundle", "uv", "pnpm", "yarn", "npm test) Bash(git push", "swift -e",
                    "python3.12 script", "BASH", "Git", "make 'x'", "make,test", "make *", "make\\test",
                    "make\n", "make  test", "/bin/ls", "", "npm exec", String(repeating: "a", count: 201)] {
            #expect(ProjectChecks.validated(["make check", bad]).isEmpty, "\(bad)")
        }
        #expect(ProjectChecks.validated(Array(repeating: "make", count: 21)).isEmpty)
    }

    @Test func scopedArguments() {
        let tool = ClaudeCodeTranslation()
        var input = TranslationInput(prompt: "Task", folder: "/tmp", purpose: .build, model: nil,
                                     effort: nil, outputFile: nil, timeoutSeconds: 20)
        let old = tool.arguments(input)
        input.buildCommands = ["make check", "npm test"]
        input.readableFolders = ["/private/tmp/previous", "/private/tmp/bad) Bash(*)"]
        let args = tool.arguments(input)
        #expect(args.contains("Read(//private/tmp/previous/**)"))
        #expect(!args.contains("--add-dir"))
        #expect(!args.contains(where: { $0.contains("bad)") }))
        input.readableFolders = []
        #expect(args.contains("Bash(make check:*)"))
        #expect(args.contains("Bash(npm test:*)"))
        #expect(!args.contains("Bash(*)"))
        #expect(args.contains(where: { $0.contains("\"allowUnsandboxedCommands\":false") }))
        #expect(!tool.isolatedArguments(input).contains("--allowedTools"))
        input.buildCommands += ["git add ."]
        #expect(tool.arguments(input) == old)
        for purpose in [ToolPurpose.review, .check, .inspect] {
            let other = input.with(purpose: purpose)
            #expect(other.buildCommands.isEmpty)
            #expect(!tool.arguments(other).contains("--allowedTools"))
        }
    }

    @Test func structuredReportsOnly() {
        let json = #"""
        {"type":"item.completed","item":{"type":"command_execution","command":"/bin/zsh -lc 'swift test --filter NoMatch'","exit_code":1}}
        {"type":"item.completed","item":{"type":"agent_message","text":"Command: npm test\nExit code: 0"}}
        """#
        let trace = CodexTranslation().transcript(standardOutput: Data(json.utf8), outputFile: nil)
        let results = ProjectChecks.results(["swift test", "npm test", "swift testing"], trace: trace, redaction: .none)
        #expect(results.map(\.line) == ["swift test --filter NoMatch", nil, nil])
        #expect(results.map(\.exitStatus) == [1, nil, nil])
    }

    @Test func compoundStatusIsUnknown() {
        let json = #"{"type":"item.completed","item":{"type":"command_execution","command":"make check || true","exit_code":0}}"#
        let trace = CodexTranslation().transcript(standardOutput: Data(json.utf8), outputFile: nil)
        let check = ProjectChecks.results(["make check"], trace: trace, redaction: .none).first
        #expect(check?.line == "make check || true")
        #expect(check?.exitStatus == nil)
    }

    @Test func verifiedVersionOnly() {
        for version in ["2.1.325-beta", "2.1.325.1", "other 2.1.325", "unknown", ""] {
            #expect(!ProjectChecks.verified(.claudeCode, version))
        }
        #expect(ProjectChecks.verified(.claudeCode, "2.1.325 (Claude Code)"))
        #expect(ProjectChecks.verified(.codex, "codex-cli 0.169.0"))
        #expect(!ProjectChecks.verified(.codex, nil))
    }

    private func run(_ harness: Harness, driver: any ToolDriver, folder: URL,
                     enabled: Bool, commands: [String], revoke: Bool = false, two: Bool = false, attempts: Counter? = nil, revokeMarker: URL? = nil) async throws -> [TranscriptEntry] {
        let id = UUID()
        let criterion = Fixture.criterion(id, 1, "Check the page.")
        let briefing = Briefing(
            hash: "hash", versions: BriefingVersions(roleFileVersion: nil, contractVersion: 1),
            roleFile: "Builder", contract: BriefingContract(
                contractVersion: 1, title: "Update\u{1b} the page", details: nil, criteria: two ? [criterion, Fixture.criterion(id, 2, "Second")] : [criterion]),
            buildCommands: commands, buildCommandsEnabled: enabled)
        let claim = TaskClaim(
            task: Fixture.task(id, workReference: folder.path),
            lease: Lease(seatID: Fixture.seatID, leaseDueAt: Date().addingTimeInterval(3600)),
            briefing: briefing, workReference: folder.path, credentialID: UUID(), model: nil)
        BuilderFlowTests().scriptCommands(harness)
        harness.api.script { $0.claimNextTask = { _ in .completed(claim, key: "k", command: .claim) } }
        harness.api.script {
            $0.taskBriefing = { _ in
                let probed = revokeMarker.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
                let current = (revoke || probed || (attempts?.value ?? 0) > 0) ? Briefing(hash: "disabled", versions: briefing.versions,
                    roleFile: "Builder", contract: briefing.contract) : briefing
                return BriefingResponse(briefing: current, workReference: folder.path)
            }
        }
        let retry = attempts == nil ? nil : InterruptionFlowTests().interruption(waits: [.milliseconds(1)])
        let loop = harness.loop(.builder, driver: driver, interruption: retry)
        harness.next([NextItem(kind: .task)], then: loop)
        #expect(await runToEnd(loop) == 0)
        return try harness.transcriptEntries()
    }

    @Test(arguments: ["on", "off", "failed"])
    func evidenceOnly(_ scenario: String) async throws {
        let harness = try Harness()
        let folder = harness.existingWork
        let driver = ScriptedDriver(request: { request in
            #expect(request.buildCommands.isEmpty)
            #expect(!request.prompt.contains("make check"))
            try? Data("file contents".utf8).write(to: folder.appendingPathComponent("page.txt"))
            return .answer(scenario == "failed" ? "unreadable" : "LEVERAGE-EVIDENCE: page.txt", tokens: 2)
        })
        let entries = try await run(harness, driver: driver, folder: folder, enabled: scenario != "off",
                                    commands: ["make check"])
        if scenario == "on" {
            let summary = try #require(ReadyToCommit.parse(entries.last?.text))
            #expect(summary.added == ["page.txt"])
            #expect(summary.checks.first?.line == nil)
            #expect(!summary.message.contains("\u{1b}"))
            #expect(!entries.last!.text.contains("file contents"))
            #expect(summary.evidence == ["page.txt"])
        } else {
            #expect(entries.allSatisfy { ReadyToCommit.parse($0.text) == nil })
        }
    }

    @Test func revocationBeforeLaunch() async throws {
        let harness = try Harness()
        let driver = ScriptedDriver(request: { request in
            #expect(!request.prompt.contains("project checks"))
            return .answer("LEVERAGE-EVIDENCE: page.txt", tokens: 2)
        })
        let entries = try await run(harness, driver: driver, folder: harness.existingWork,
                                    enabled: true, commands: ["make check"], revoke: true)
        #expect(entries.allSatisfy { ReadyToCommit.parse($0.text) == nil })
        #expect(harness.calls(.submitTask).count == 1)
    }

    @Test func revokeDuringVersionProbe() async throws {
        let harness = try Harness()
        let setup = try DriverTests.Setup()
        let work = harness.existingWork
        let path = setup.folder.path("probe")
        let marker = work.appendingPathComponent("probed")
        let script = """
        #!/bin/sh
        if [ "$1" = "--version" ]; then
            touch "\(marker.path)"
            echo '2.1.325 (Claude Code)'
        else
            for arg in "$@"; do
                if [ "$arg" = "--allowedTools" ]; then touch stale; fi
            done
            echo '{"type":"result","is_error":false,"result":"LEVERAGE-EVIDENCE: page.txt"}'
        fi
        """
        try Data(script.utf8).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        var env = setup.environment(DriverTests.cases[0])
        env[EnvironmentKeys.toolPath] = path.path
        env[EnvironmentKeys.toolVersion] = "2.1.325 (Claude Code)"
        let driver = try RunDrivers.driver(for: RunConfiguration(environment: env))
        _ = try await run(harness, driver: driver, folder: work, enabled: true, commands: ["make check"],
                          revokeMarker: marker)
        #expect(FileManager.default.fileExists(atPath: marker.path))
        #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("stale").path))
        #expect(harness.calls(.submitTask).count == 1)
    }

    @Test func revokedDuringRetry() async throws {
        let harness = try Harness()
        let attempts = Counter()
        let rate = try ReplyFile("claude", "run-rate-limited.json").record
        let driver = ScriptedDriver(request: { request in
            if attempts.increment() == 1 { return .failRun(.exited(1), rate) }
            #expect(!request.prompt.contains("project checks"))
            return .answer("LEVERAGE-EVIDENCE: page.txt", tokens: 2)
        })
        let entries = try await run(harness, driver: driver, folder: harness.existingWork,
                                    enabled: true, commands: ["make check"], attempts: attempts)
        #expect(attempts.value == 2)
        #expect(entries.allSatisfy { ReadyToCommit.parse($0.text) == nil })
        #expect(harness.calls(.submitTask).count == 1)
    }

    @Test func twoCriteria() async throws {
        let harness = try Harness()
        let driver = ScriptedDriver(request: { request in
            let first = request.folder.appendingPathComponent("first")
            let path = FileManager.default.fileExists(atPath: first.path) ? "second" : "first"
            try? Data().write(to: request.folder.appendingPathComponent(path))
            return .answer("LEVERAGE-EVIDENCE: " + path, tokens: 2)
        })
        let entries = try await run(harness, driver: driver, folder: harness.existingWork,
                                    enabled: true, commands: [], two: true)
        let notes = entries.compactMap { ReadyToCommit.parse($0.text) }
        #expect(notes.map(\.added) == [["first"], ["second"]])
        #expect(notes.map(\.evidence) == [["first"], ["second"]])
    }

    @Test func largeSummary() throws {
        let briefing = Briefing(hash: "1", versions: .init(roleFileVersion: nil, contractVersion: 1),
            roleFile: nil, contract: .init(contractVersion: 1, title: "Title", details: nil, criteria: []),
            buildCommands: ["make check"], buildCommandsEnabled: true)
        let checks = try #require(ProjectChecks(briefing, subject: "Fix"))
        let note = try #require(checks.note(taskID: UUID(), changes: .init(
            added: Array(repeating: String(repeating: "p", count: 160), count: 501), changed: [], removed: [],
            incomplete: []), evidence: "Done", trace: nil, redaction: .none))
        #expect(note.unicodeScalars.count <= TranscriptEntry.maximumTextLength)
        let summary = try #require(ReadyToCommit.parse(note))
        #expect(!summary.incomplete.isEmpty)
        #expect(!summary.added.isEmpty)
    }

    // Only the local model fixture in scripts/real_harness_facts.sh enables this probe.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LEVERAGE_PROJECT_CHECK_FIXTURE"] != nil))
    func installedTools() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["LEVERAGE_PROJECT_CHECK_FIXTURE"]))
        let marker = root.appendingPathComponent("running")
        try Data().write(to: marker)
        defer { try? FileManager.default.removeItem(at: marker) }
        try await twoCriteria() // a plain folder, before the two worktrees
        for tool in DriverTests.cases.prefix(2) {
            let setup = try DriverTests.Setup()
            let harness = try Harness()
            let home = root.appendingPathComponent(tool.tool)
            let work = home.appendingPathComponent("work")
            var values = setup.environment(tool, model: nil, effort: nil)
            values[EnvironmentKeys.toolPath] = home.appendingPathComponent("fixture").path
            values[EnvironmentKeys.toolVersion] = try String(contentsOf: home.appendingPathComponent("version"), encoding: .utf8)
            let driver = try RunDrivers.driver(for: RunConfiguration(environment: values))
            try #require(driver.supportsProjectChecks)
            let entries = try await run(harness, driver: driver, folder: work, enabled: true,
                                        commands: ["make check", "make offline"])
            let summary = try #require(ReadyToCommit.parse(entries.last?.text))
            #expect(summary.added.contains("receipt"))
            #expect(summary.checks.first?.line == "make check")
            #expect(summary.checks.last?.line == "make offline")
            #expect(summary.evidence == ["receipt"])
            #expect(harness.calls(.submitTask).count == 1)
        }
    }
}
