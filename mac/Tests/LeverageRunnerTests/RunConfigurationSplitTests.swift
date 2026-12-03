import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

// ADR 0022, migration step 8: the run's configuration is split into its
// neutral part (`RunConfiguration`) and its runtime's (`ToolSettings` for a
// command-line harness), and the driver is chosen by the runtime. Nothing a
// tool is given changes: each tool's process, read without starting it, is
// held to the golden arguments of `DriverTests.expectedArguments` (PV-2).
@Suite("Run configuration split by runtime")
struct RunConfigurationSplitTests {
    /// The driver `main`, `Probe` and `EvalRun` would start for `test`.
    private func processDriver(_ setup: DriverTests.Setup, _ test: DriverTests.Case,
                               model: String? = "model-x", effort: String? = "high") throws -> ProcessToolDriver {
        let run = try RunConfiguration(environment: setup.environment(test, model: model, effort: effort))
        return try #require((try RunDrivers.driver(for: run) as? IsolatedProcessToolDriver)?.process)
    }

    /// Where Codex is told to write its answer; any absolute path.
    private static let outputFile = URL(fileURLWithPath: "/leverage-scratch/last-message.txt")

    private func subprocess(_ driver: ProcessToolDriver, _ request: ToolRunRequest) -> SubprocessRequest {
        driver.subprocess(for: request, outputFile: driver.translation.usesOutputFile ? Self.outputFile : nil)
    }

    @Test("each tool's arguments for a build, a review and the check are the golden ones",
          arguments: DriverTests.cases, [ToolPurpose.build, .review, .check])
    func goldenArguments(test: DriverTests.Case, purpose: ToolPurpose) throws {
        let setup = try DriverTests.Setup()
        let driver = try processDriver(setup, test)
        let prompt = purpose == .review
            ? DriverTests.reviewPrompt : (purpose == .build ? DriverTests.buildPrompt : Prompts.ready)

        let process = subprocess(driver, ToolRunRequest(prompt: prompt, folder: setup.work, purpose: purpose))

        let expected = DriverTests.expectedArguments(test, purpose, prompt: prompt, folder: setup.work.path)
        #expect(!expected.isEmpty)
        #expect(DriverTests.normalised(process.arguments) == expected)
        #expect(process.executable == setup.tools.tool(test.tool).path)
        #expect(process.workingDirectory == setup.work.path)
        #expect(process.timeLimit == .seconds(120))
    }

    @Test("each tool's environment is the catalog's, from the run's neutral part and its tool settings",
          arguments: DriverTests.cases)
    func toolEnvironment(test: DriverTests.Case) throws {
        let setup = try DriverTests.Setup()
        let values = setup.environment(test)
        let driver = try processDriver(setup, test)
        let entry = try #require(ProviderCatalog.entry(for: test.provider))

        let process = subprocess(driver, ToolRunRequest(
            prompt: DriverTests.buildPrompt, folder: setup.work, purpose: .build))

        #expect(process.environment == ProviderCatalog.toolEnvironment(
            for: entry, from: values.filter { !$0.key.hasPrefix("LEVERAGE_") },
            toolFolder: setup.tools.bin.path, accountFolder: test.accountVariable == nil ? nil : setup.account.path,
            supportFolder: setup.folder.path("support").path, toolDir: setup.tools.bin.path))
        #expect(process.environment.keys.allSatisfy { !$0.hasPrefix("LEVERAGE_") })
        if let variable = test.accountVariable {
            #expect(process.environment[variable] == setup.account.path)
        }
    }

    @Test("with no model and no effort, or for the check, neither is passed", arguments: DriverTests.cases)
    func noSeatModel(test: DriverTests.Case) throws {
        let setup = try DriverTests.Setup()
        let unset = try processDriver(setup, test, model: nil, effort: nil)
        let set = try processDriver(setup, test)
        let build = subprocess(unset, ToolRunRequest(
            prompt: DriverTests.buildPrompt, folder: setup.work, purpose: .build)).arguments
        let check = subprocess(set, ToolRunRequest(prompt: Prompts.ready, folder: setup.work, purpose: .check))
            .arguments
        for flag in ["--model", "-m", "--effort"] {
            #expect(!build.contains(flag))
            #expect(!check.contains(flag))
        }
    }

    @Test("a job's time limit only shortens the run", arguments: DriverTests.cases)
    func jobTimeLimit(test: DriverTests.Case) throws {
        let setup = try DriverTests.Setup()
        let driver = try processDriver(setup, test)
        let shorter = subprocess(driver, ToolRunRequest(
            prompt: Prompts.ready, folder: setup.work, purpose: .check, timeLimitSeconds: 30, seatModel: true))
        let longer = subprocess(driver, ToolRunRequest(
            prompt: Prompts.ready, folder: setup.work, purpose: .check, timeLimitSeconds: 5000, seatModel: true))
        #expect(shorter.timeLimit == .seconds(30))
        #expect(longer.timeLimit == .seconds(120))
        #expect(shorter.arguments.contains("model-x"))
        if test.tool == "agy" {
            #expect(shorter.arguments.contains("30s"))
            #expect(longer.arguments.contains("120s"))
        }
    }

    @Test("every login runs on one command-line harness, whose settings name its tool")
    func everyLoginIsACommandLineRun() throws {
        let setup = try DriverTests.Setup()
        for test in DriverTests.cases {
            let run = try RunConfiguration(environment: setup.environment(test))
            let provider = try #require(Provider(rawValue: test.provider))
            #expect(run.provider == provider)
            #expect(run.harness.descriptor.acceptedLogins.contains(provider))
            #expect(run.harness.descriptor.runtime == .cliTool)
            let tool = try #require(run.tool)
            #expect(tool.toolPath == setup.tools.tool(test.tool).path)
            #expect(tool.accountFolder == (test.accountVariable == nil ? nil : setup.account.path))
        }
    }

    @Test("an API token runs on opencode, and a run that does not say it is on a token is refused",
          arguments: Provider.allCases.filter { $0.kind != .login })
    func tokenRefused(provider: Provider) throws {
        #expect(ProviderTables.generated.harness(for: provider)?.harness == .opencode)
        let setup = try DriverTests.Setup()
        var values = setup.environment(DriverTests.cases[0])
        values["LEVERAGE_PROVIDER"] = provider.rawValue
        #expect(throws: RunnerConfigurationError.credentialKindNotProviders(provider: provider, kind: .login)) {
            try RunConfiguration(environment: values)
        }
    }

    @Test("a harness on Leverage's own loop is refused with a clear error, not run")
    func leverageLoopRefused() throws {
        let setup = try DriverTests.Setup()
        let error = RunnerConfigurationError.runtimeNotBuilt(harness: "claude_code", runtime: "leverage_loop")
        #expect(throws: error) {
            try RuntimeSettings(
                runtime: .leverageLoop, harness: .claudeCode, provider: .claude,
                environment: setup.environment(DriverTests.cases[0]))
        }
        #expect(error.description == "the harness claude_code runs on leverage_loop, which this runner does not have yet")
    }
}
