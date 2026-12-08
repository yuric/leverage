import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

/// The owner's decisions of 2026-12-03, "Allow best-effort" and "I want
/// anti-gravity and grok to work" (FR-131): every shipping harness runs a
/// mention reply or a recommendation with what its tool offers (no flag at
/// all on Antigravity), in a new folder, with an allow-listed child
/// environment that holds no seat token. These tests read each invocation
/// without starting it; none of it is verified.
@Suite("Best-effort reply isolation, per harness")
struct ReplyIsolationTranslationTests {
    static let prompt = "LEVERAGE MENTION\nAnswer from the quoted material."

    /// The arguments of the isolated invocation, for any purpose the caller
    /// names: a reply never runs with a build's or a review's flags.
    static func expected(_ test: DriverTests.Case, folder: String) -> [String] {
        switch test.tool {
        case "claude":
            ["-p", prompt, "--output-format", "json", "--no-session-persistence", "--permission-mode", "dontAsk",
             "--strict-mcp-config", "--setting-sources", "user", "--tools", "", "--model", "model-x", "--effort", "high"]
        case "codex":
            ["exec", prompt, "--json", "--sandbox", "read-only", "--skip-git-repo-check", "--ephemeral",
             "-C", folder, "-o", "<file>", "-m", "model-x"]
        case "agy":
            // No mode: --mode plan answers with a plan to approve, and no flag turns its tools off.
            ["-p", prompt, "--output-format", "json", "--print-timeout", "120s", "--model", "model-x", "--effort", "high"]
        case "grok":
            // Plan mode: answered one maintainer run, not verified.
            ["-p", prompt, "--cwd", folder, "--output-format", "json", "--permission-mode", "plan",
             "-m", "model-x"]
        default:
            []
        }
    }

    @Test("every shipping harness is best-effort, not verified, and its translation has an isolated invocation")
    func shippingHarnesses() {
        for descriptor in ProviderTables.generated.harnesses {
            #expect(descriptor.replyIsolation == .bestEffort, "\(descriptor.harness)")
            #expect(!descriptor.canDisableFileAndShellTools, "\(descriptor.harness)")
            #expect(HarnessTranslations.translation(for: descriptor.harness) is any IsolatedHarnessTranslation,
                    "\(descriptor.harness)")
        }
    }

    @Test("a login harness's isolated invocation never uses a build's flags, whatever the purpose",
          arguments: DriverTests.cases, ToolPurpose.allCases)
    func loginArguments(test: DriverTests.Case, purpose: ToolPurpose) throws {
        let setup = try DriverTests.Setup()
        let run = try RunConfiguration(environment: setup.environment(test))
        #expect(try RunDrivers.driver(for: run) is IsolatedProcessToolDriver)
        guard case .cliTool(let tool) = run.runtime else { Issue.record("not a command-line tool"); return }
        let driver = ProcessToolDriver(run: run, tool: tool)
        let translation = try #require(driver.translation as? any IsolatedHarnessTranslation)
        let request = ToolRunRequest(prompt: Self.prompt, folder: setup.work, purpose: purpose, seatModel: true)
        let outputFile = translation.usesOutputFile ? URL(fileURLWithPath: "/leverage-scratch/last") : nil

        let isolated = driver.subprocess(for: request, outputFile: outputFile, isolated: translation)

        #expect(DriverTests.normalised(isolated.arguments) == Self.expected(test, folder: setup.work.path))
        #expect(isolated.workingDirectory == setup.work.path)
        #expect(isolated.environment[EnvironmentKeys.seatToken] == nil)
        #expect(isolated.environment.keys.allSatisfy { !$0.hasPrefix("LEVERAGE_") })
        #expect(!isolated.environment.values.contains { $0.contains(DriverTests.fakeSeatToken) })
        #expect(isolated.environment == tool.toolEnvironment)
        if let variable = test.accountVariable {
            #expect(isolated.environment[variable] == setup.account.path)
        }
    }

    @Test("opencode's isolated invocation runs leverage-readonly with its own folders, switches and key only")
    func openCode() throws {
        let setup = try OpenCodeTranslationTests.Setup()
        let run = try setup.run()
        let driver = try setup.driver(run)
        let translation = try #require(driver.translation as? any IsolatedHarnessTranslation)
        let request = ToolRunRequest(prompt: Self.prompt, folder: setup.work, purpose: .build, seatModel: true)

        let isolated = driver.subprocess(for: request, outputFile: nil, isolated: translation)
        let ordinaryCheck = driver.subprocess(
            for: ToolRunRequest(prompt: Self.prompt, folder: setup.work, purpose: .check, seatModel: true),
            outputFile: nil)

        #expect(isolated.arguments == [
            "run", "--standalone", "--format", "json", "--model", "leverage/\(OpenCodeTranslationTests.model)",
            "--agent", "leverage-readonly",
        ])
        // The inline configuration, the run's state folders, the switches
        // and the key are what keep the read-only agent off the owner's own
        // opencode settings: the isolated run keeps every one of them.
        #expect(isolated.environment == ordinaryCheck.environment)
        #expect(isolated.environment["OPENCODE_CONFIG_CONTENT"] != nil)
        #expect(isolated.environment["OPENCODE_DISABLE_PROJECT_CONFIG"] == "1")
        #expect(isolated.environment["XDG_CONFIG_HOME"] == (try #require(run.runFolder)).path + "/config")
        #expect(isolated.environment["LEVERAGE_OPENCODE_API_KEY"] == OpenCodeTranslationTests.token)
        #expect(isolated.environment.keys.filter { $0.hasPrefix("LEVERAGE_") } == ["LEVERAGE_OPENCODE_API_KEY"])
        #expect(isolated.environment[EnvironmentKeys.seatToken] == nil)
    }

    @Test("a harness with no reply isolation gets no isolated driver, even with an isolated translation")
    func noIsolation() throws {
        let setup = try DriverTests.Setup()
        let run = try RunConfiguration(environment: setup.environment(DriverTests.cases[0]))
        guard case .cliTool(let tool) = run.runtime else { Issue.record("not a command-line tool"); return }
        let process = ProcessToolDriver(run: run, tool: tool)
        let base = run.harness.descriptor
        func descriptor(verified: Bool, bestEffort: Bool) -> HarnessDescriptor {
            HarnessDescriptor(harness: base.harness, displayName: base.displayName, runtime: base.runtime,
                acceptedLogins: base.acceptedLogins, acceptedTokenWireFamilies: base.acceptedTokenWireFamilies,
                canReview: base.canReview, canAct: base.canAct, canRunCommands: base.canRunCommands,
                canDisableFileAndShellTools: verified, allowsBestEffortIsolation: bestEffort, tool: base.tool)
        }
        #expect(IsolatedProcessToolDriver(process, descriptor: descriptor(verified: false, bestEffort: false)) == nil)
        #expect(IsolatedProcessToolDriver(process, descriptor: descriptor(verified: false, bestEffort: true)) != nil)
        #expect(IsolatedProcessToolDriver(process, descriptor: descriptor(verified: true, bestEffort: false)) != nil)
    }
}
