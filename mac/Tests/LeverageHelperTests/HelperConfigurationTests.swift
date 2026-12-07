import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

/// The helper's inputs come from its environment (§2.4) and its token from
/// the first line of its standard input; it fails closed without the token
/// (PK-4).
@Suite("Helper configuration")
struct HelperConfigurationTests {
    private let base = [
        "HOME": "/Users/standin", "PATH": "/usr/bin:/bin",
        EnvironmentKeys.apiURL: "http://127.0.0.1:47130",
    ]

    @Test("without the helper's token it refuses to start; one in the environment is never read")
    func failsClosedWithoutToken() {
        var environment = base
        environment[EnvironmentKeys.helperToken] = MadeUp.helperToken
        #expect(throws: HelperConfiguration.Failure.missingHelperToken) {
            try HelperConfiguration(
                helperToken: "", environment: environment,
                executablePath: "/Applications/Leverage.app/Contents/MacOS/LeverageHelper")
        }
    }

    @Test("a stray helper token in the environment is not handed on to children")
    func strayEnvironmentTokenDropped() throws {
        var environment = base
        environment[EnvironmentKeys.helperToken] = "lvh_made_up_stray_environment_value"
        let configuration = try HelperConfiguration(
            helperToken: MadeUp.helperToken, environment: environment, executablePath: "/x/LeverageHelper")
        #expect(configuration.helperToken == MadeUp.helperToken)
        #expect(configuration.settings.environment[EnvironmentKeys.helperToken] == nil)
    }

    @Test("the defaults: the runner beside the helper, the support folder in Application Support, no tool folder")
    func defaults() throws {
        var environment = base

        let configuration = try HelperConfiguration(helperToken: MadeUp.helperToken, environment: environment, executablePath: "/Applications/Leverage.app/Contents/MacOS/LeverageHelper")

        #expect(configuration.helperToken == MadeUp.helperToken)
        #expect(configuration.settings.apiBaseURL == URL(string: "http://127.0.0.1:47130"))
        #expect(configuration.settings.runnerPath == "/Applications/Leverage.app/Contents/MacOS/LeverageRunner")
        #expect(configuration.settings.supportFolder.path == "/Users/standin/Library/Application Support/leverage")
        #expect(configuration.settings.toolDir == nil)
        // The token is the configuration's, never part of what children are built from.
        #expect(configuration.settings.environment[EnvironmentKeys.helperToken] == nil)
    }

    @Test("the environment's overrides are used")
    func overrides() throws {
        var environment = base
        environment[EnvironmentKeys.runnerPath] = "/tmp/runner"
        environment[EnvironmentKeys.supportDir] = "/tmp/support"
        environment[EnvironmentKeys.toolDir] = "/tmp/tools"

        let configuration = try HelperConfiguration(helperToken: MadeUp.helperToken, environment: environment, executablePath: "/x/LeverageHelper")

        #expect(configuration.settings.runnerPath == "/tmp/runner")
        #expect(configuration.settings.supportFolder.path == "/tmp/support")
        #expect(configuration.settings.toolDir == "/tmp/tools")
    }

    @Test("the read defaults to fifteen seconds and the test limit can be set at startup")
    func readTimeout() throws {
        var environment = base
        let program = "/test/LeverageHelper"
        #expect(try HelperConfiguration(helperToken: MadeUp.helperToken, environment: environment, executablePath: program).readTimeout == .seconds(15))
        environment[EnvironmentKeys.readTimeoutSeconds] = "2"
        #expect(try HelperConfiguration(helperToken: MadeUp.helperToken, environment: environment, executablePath: program).readTimeout == .seconds(2))
    }

    @Test("an app bundle refuses to start with a provider API override, even in memory mode")
    func bundledOverrideRefusesStartup() {
        var environment = base
        environment[EnvironmentKeys.tokenStore] = "memory"
        environment[EnvironmentKeys.providerAPIBase] = "http://127.0.0.1:47198"
        #expect(throws: ProviderHTTP.Failure.self) {
            try HelperConfiguration(helperToken: MadeUp.helperToken, environment: environment, executablePath: "/Applications/Leverage.app/Contents/MacOS/LeverageHelper")
        }
    }

    /// FR-074: the runner's token sign-in probe reaches the stand-in the
    /// helper was given, not the provider's catalog URL. The runner gets
    /// only the address the helper's own executor accepted.
    @Test("a development helper hands the runner the loopback provider address it accepted")
    func overrideReachesRunner() throws {
        var environment = base
        environment[EnvironmentKeys.providerAPIBase] = "http://127.0.0.1:47198"
        let configuration = try HelperConfiguration(helperToken: MadeUp.helperToken, environment: environment, executablePath: "/x/LeverageHelper")
        #expect(configuration.settings.environment[EnvironmentKeys.providerAPIBase] == nil)
        let runner = RunnerEnvironment.build(
            settings: configuration.settings, provider: Provider.claudeApi.rawValue,
            tool: LocatedTool(path: "/x/opencode", version: "2.4.3"), accountFolder: nil)
        #expect(runner[EnvironmentKeys.providerAPIBase] == "http://127.0.0.1:47198")
        // The runner validates it as the helper did.
        let runnerHTTP = try ProviderHTTP(executableURL: URL(fileURLWithPath: "/x/LeverageRunner"), environment: runner)
        #expect(runnerHTTP.loopbackOverride?.absoluteString == "http://127.0.0.1:47198")
    }

    @Test("without an override the runner's environment has no provider address, as before")
    func noOverrideNoRunnerAddress() throws {
        var environment = base
        for program in ["/x/LeverageHelper", "/Applications/Leverage.app/Contents/MacOS/LeverageHelper"] {
            let configuration = try HelperConfiguration(helperToken: MadeUp.helperToken, environment: environment, executablePath: program)
            #expect(configuration.settings.providerAPIBase == nil)
            let runner = RunnerEnvironment.build(
                settings: configuration.settings, provider: Provider.claudeApi.rawValue,
                tool: LocatedTool(path: "/x/opencode", version: "2.4.3"), accountFolder: nil)
            #expect(runner[EnvironmentKeys.providerAPIBase] == nil)
        }
    }

    @Test("a description of the configuration never shows the token")
    func descriptionHidesToken() throws {
        var environment = base
        let configuration = try HelperConfiguration(helperToken: MadeUp.helperToken, environment: environment, executablePath: "/x/LeverageHelper")

        #expect(!String(describing: configuration).contains(MadeUp.helperToken))
        #expect(!String(reflecting: configuration).contains(MadeUp.helperToken))
    }

    @Test("the helper gives a stopped runner the shared stop grace")
    func stopGraceIsShared() {
        #expect(HelperTimings.standard.stopGrace == StopTimings.runnerStopGrace)
    }
}
