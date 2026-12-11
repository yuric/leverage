import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// The run's inputs from the environment (plan §2.4) and the seat token from
// the first line of standard input: fail closed without a seat token, and
// without an account folder for a provider that keeps one (PV-6).
@Suite("Runner configuration")
struct RunnerConfigurationTests {
    let folder: TemporaryFolder
    let account: URL
    let fakeToken = "lvs_made_up_seat_token_for_tests_only"

    init() throws {
        folder = try TemporaryFolder(prefix: "leverage-runner-config")
        account = try folder.folder("account")
    }

    func environment(_ provider: String = "claude", role: String = "builder") -> [String: String] {
        [
            "LEVERAGE_API_URL": "http://127.0.0.1:49152",
            "LEVERAGE_SEAT_ROLE": role,
            "LEVERAGE_PROVIDER": provider,
            "LEVERAGE_TOOL_PATH": "/opt/example/bin/\(provider)",
            "LEVERAGE_SETTINGS_DIR": account.path,
            "LEVERAGE_WORK_ROOT": folder.path("work").path,
            "HOME": folder.url.path,
            "TMPDIR": folder.url.path,
            "LANG": "en_US.UTF-8",
            "USER": "standin",
        ]
    }

    func refusal(_ change: (inout [String: String]) -> Void, base: [String: String]? = nil)
        -> RunnerConfigurationError? {
        var values = base ?? environment()
        change(&values)
        do {
            _ = try RunnerConfiguration(environment: values, readSeatToken: { fakeToken })
            return nil
        } catch let error as RunnerConfigurationError {
            return error
        } catch {
            Issue.record("unexpected error \(error)")
            return nil
        }
    }

    @Test("a complete environment is read")
    func reads() throws {
        var values = environment()
        values["LEVERAGE_MODEL"] = "claude-model-1"
        values["LEVERAGE_EFFORT"] = "high"
        values["LEVERAGE_TOOL_TIMEOUT_SECONDS"] = "120"
        let configuration = try RunnerConfiguration(environment: values, readSeatToken: { fakeToken })
        #expect(configuration.apiBaseURL.absoluteString == "http://127.0.0.1:49152")
        #expect(configuration.seatToken == fakeToken)
        #expect(configuration.role == .builder)
        #expect(configuration.run.provider == .claude)
        #expect(configuration.run.model == "claude-model-1")
        #expect(configuration.run.effort == "high")
        #expect(configuration.run.timeoutSeconds == 120)
        #expect(try #require(configuration.run.tool).accountFolder == account.path)
        #expect(configuration.workRoot.path == folder.path("work").path)
    }

    @Test("defaults: a tool run is limited to 1800 seconds; an empty model or effort is the tool's default")
    func defaults() throws {
        var values = environment()
        values["LEVERAGE_MODEL"] = ""
        values["LEVERAGE_EFFORT"] = ""
        let configuration = try RunnerConfiguration(environment: values, readSeatToken: { fakeToken })
        #expect(configuration.run.timeoutSeconds == 1800)
        #expect(configuration.run.model == nil)
        #expect(configuration.run.effort == nil)
    }

    @Test("without a work root, task folders go under the support folder's work folder")
    func workRootDefault() throws {
        var values = environment()
        values["LEVERAGE_WORK_ROOT"] = nil
        values["LEVERAGE_SUPPORT_DIR"] = folder.path("support").path
        #expect(try RunnerConfiguration(environment: values, readSeatToken: { fakeToken }).workRoot.path == folder.path("support", "work").path)
        values["LEVERAGE_SUPPORT_DIR"] = nil
        #expect(try RunnerConfiguration(environment: values, readSeatToken: { fakeToken }).workRoot.path
                == folder.path("Library", "Application Support", "leverage", "work").path)
    }

    @Test("a seat token that does not arrive on standard input is refused, and never named")
    func noToken() {
        for failure in [StandardInputLine.Failure.empty, .tooLong, .timedOut, .notText, .readFailed(EIO)] {
            #expect(throws: RunnerConfigurationError.seatToken(failure)) {
                try RunnerConfiguration(environment: environment(), readSeatToken: { throw failure })
            }
            let text = RunnerConfigurationError.seatToken(failure).description
            #expect(text.contains("seat token") && !text.contains(fakeToken))
        }
    }

    @Test("a first line that is not a seat token is refused, and never named")
    func notASeatToken() {
        for line in ["lvh_madeUpHelperTokenNotASeat", "LVRG-TOKEN-0123456789ab", "made-up-seat-token"] {
            #expect(throws: RunnerConfigurationError.notSeatToken) {
                try RunnerConfiguration(environment: environment(), readSeatToken: { line })
            }
        }
        #expect(!RunnerConfigurationError.notSeatToken.description.contains("made-up"))
    }

    @Test("the seat token comes from standard input only: one in the environment is never read")
    func tokenNotFromEnvironment() throws {
        var values = environment()
        values["LEVERAGE_SEAT_TOKEN"] = "lvs_made_up_stray_environment_value"
        #expect(try RunnerConfiguration(environment: values, readSeatToken: { fakeToken }).seatToken == fakeToken)
    }

    @Test("the seat token is the first line of standard input; a token run's API token is the next")
    func tokensReadInOrder() throws {
        var fds: [Int32] = [-1, -1]
        try #require(pipe(&fds) == 0)
        defer { close(fds[0]) }
        let input = Array("\(fakeToken)\nLVRG-TOKEN-0123456789ab\n".utf8)
        try #require(input.withUnsafeBytes { write(fds[1], $0.baseAddress, $0.count) } == input.count)
        close(fds[1])
        var values = environment("openrouter")
        values["LEVERAGE_TOOL_PATH"] = "/opt/example/bin/opencode"
        values["LEVERAGE_SETTINGS_DIR"] = nil
        values[EnvironmentKeys.credentialKind] = "api_token"
        values[EnvironmentKeys.model] = "anthropic/claude-sonnet-5.5"
        values[EnvironmentKeys.toolVersion] = "2.0.0-standin"

        let configuration = try RunnerConfiguration(
            environment: values, readSeatToken: { try RunnerConfiguration.readSeatToken(from: fds[0]) },
            readProviderToken: { try ProviderSecret.readLine(from: fds[0]) })

        #expect(configuration.seatToken == fakeToken)
        #expect(configuration.run.providerToken == ProviderSecret("LVRG-TOKEN-0123456789ab"))
        #expect(!configuration.description.contains(fakeToken))
    }

    @Test("an unknown role or a provider that is not a login is refused")
    func roleAndProvider() {
        #expect(refusal { $0["LEVERAGE_SEAT_ROLE"] = nil } == .missing("LEVERAGE_SEAT_ROLE"))
        #expect(refusal { $0["LEVERAGE_SEAT_ROLE"] = "auditor" } == .unsupportedRole("auditor"))
        #expect(refusal { $0["LEVERAGE_PROVIDER"] = "claude_api" }
            == .credentialKindNotProviders(provider: .claudeApi, kind: .login))
        #expect(refusal { $0["LEVERAGE_PROVIDER"] = "made_up" } == .unsupportedProvider("made_up"))
        #expect(refusal { $0["LEVERAGE_PROVIDER"] = nil } == .missing("LEVERAGE_PROVIDER"))
    }

    @Test("the tool's path must be given and absolute")
    func toolPath() {
        #expect(refusal { $0["LEVERAGE_TOOL_PATH"] = nil } == .missing("LEVERAGE_TOOL_PATH"))
        #expect(refusal { $0["LEVERAGE_TOOL_PATH"] = "claude" } == .notAbsolute("LEVERAGE_TOOL_PATH"))
    }

    @Test("a time limit that is not a positive number of seconds is refused")
    func timeout() {
        #expect(refusal { $0["LEVERAGE_TOOL_TIMEOUT_SECONDS"] = "soon" } == .invalidTimeout("soon"))
        #expect(refusal { $0["LEVERAGE_TOOL_TIMEOUT_SECONDS"] = "0" } == .invalidTimeout("0"))
    }

    @Test("Every login with no account folder is refused unless the developer switch is set (PV-6)",
          arguments: ["claude", "codex", "gemini", "grok"])
    func accountFolder(provider: String) throws {
        let base = environment(provider)
        let expected = Provider(rawValue: provider)!
        #expect(refusal({ $0["LEVERAGE_SETTINGS_DIR"] = nil }, base: base) == .noAccountFolder(expected))
        #expect(refusal({ $0["LEVERAGE_SETTINGS_DIR"] = "" }, base: base) == .noAccountFolder(expected))
        #expect(refusal({ $0["LEVERAGE_SETTINGS_DIR"] = nil; $0["LEVERAGE_DEV_TOOL_LOGIN"] = "yes" }, base: base)
                == .noAccountFolder(expected))

        var developer = base
        developer["LEVERAGE_SETTINGS_DIR"] = nil
        developer["LEVERAGE_DEV_TOOL_LOGIN"] = "1"
        let configuration = try RunnerConfiguration(environment: developer, readSeatToken: { fakeToken })
        #expect(try #require(configuration.run.tool).accountFolder == nil)
    }

    @Test("an account folder that does not exist is refused")
    func accountFolderMissing() {
        let missing = folder.path("no-such-account").path
        #expect(refusal { $0["LEVERAGE_SETTINGS_DIR"] = missing } == .accountFolderMissing(missing))
    }

    // The review rule is a harness fact (api/contract/harnesses/, ADR 0022),
    // which the runner reads from the descriptor.
    @Test("a Reviewer starts exactly on a login whose harness can review (FR-063)",
          arguments: ["claude", "codex", "gemini", "grok"])
    func reviewerFollowsTheHarnessDescriptor(provider: String) throws {
        let login = try #require(Provider(rawValue: provider))
        let harness = try #require(ProviderTables.generated.harness(for: login))
        let refused = refusal({ _ in }, base: environment(provider, role: "reviewer"))
        #expect(refused == (harness.canReview ? nil : .reviewerNotOffered(login)), "\(provider)")
    }

    @Test("Gemini and Grok use their isolated account folders and set their environment", arguments: ["gemini", "grok"])
    func isolatedAccountFolders(provider: String) throws {
        let values = environment(provider)
        let configuration = try RunnerConfiguration(environment: values, readSeatToken: { fakeToken })
        let tool = try #require(configuration.run.tool)
        #expect(tool.accountFolder == account.path)
        if provider == "gemini" {
            #expect(tool.toolEnvironment["HOME"] == account.path)
            #expect(tool.toolEnvironment["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1")
            #expect(tool.toolEnvironment["GIT_CONFIG_GLOBAL"] == "\(folder.url.path)/.gitconfig")
        } else {
            #expect(tool.toolEnvironment["GROK_HOME"] == account.path)
            #expect(tool.toolEnvironment["GROK_DISABLE_AUTOUPDATER"] == "1")
            let socket = try #require(tool.toolEnvironment["GROK_LEADER_SOCKET"])
            #expect(socket.utf8.count <= 103)
        }
    }

    @Test("LEVERAGE_DEV_TOOL_LOGIN=1 on Gemini keeps host HOME and omits account-scoped file-token storage")
    func geminiDevLoginKeepsHostKeychain() throws {
        var values = environment("gemini")
        values["LEVERAGE_SETTINGS_DIR"] = nil
        values["LEVERAGE_DEV_TOOL_LOGIN"] = "1"
        let configuration = try RunnerConfiguration(environment: values, readSeatToken: { fakeToken })
        let tool = try #require(configuration.run.tool)
        #expect(tool.accountFolder == nil)
        #expect(tool.toolEnvironment["HOME"] == values["HOME"])
        #expect(tool.toolEnvironment["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == nil)
        #expect(tool.toolEnvironment["GIT_CONFIG_GLOBAL"] == nil)
    }

    @Test("a Gemini reviewer is refused: agy's plan mode did not answer a plain prompt (step 0, CL-8)")
    func geminiReviewer() {
        let values = environment("gemini", role: "reviewer")
        #expect(refusal({ _ in }, base: values) == .reviewerNotOffered(.gemini))
    }

    @Test("General runs on every login", arguments: ["claude", "codex", "gemini", "grok"])
    func generalOnEveryLogin(provider: String) throws {
        let values = environment(provider, role: "general")
        let configuration = try RunnerConfiguration(environment: values, readSeatToken: { fakeToken })
        #expect(configuration.role == .general)
        #expect(configuration.run.provider.rawValue == provider)
        #expect(configuration.continuing == nil)
    }

    @Test("General reads the task or review it was started with", arguments: ["claude", "gemini"])
    func generalContinuation(provider: String) throws {
        let id = UUID()
        var values = environment(provider, role: "general")

        values["LEVERAGE_CONTINUE_TASK_ID"] = id.contractString
        #expect(try RunnerConfiguration(environment: values, readSeatToken: { fakeToken }).continuing == .task(id))

        values["LEVERAGE_CONTINUE_TASK_ID"] = nil
        values["LEVERAGE_CONTINUE_REVIEW_ID"] = id.contractString
        #expect(try RunnerConfiguration(environment: values, readSeatToken: { fakeToken }).continuing == .review(id))
    }

    @Test("the configuration never prints the seat token")
    func noTokenInDescription() throws {
        let configuration = try RunnerConfiguration(environment: environment(), readSeatToken: { fakeToken })
        #expect(!String(describing: configuration).contains(fakeToken))
        #expect(!String(reflecting: configuration).contains(fakeToken))
        var dumped = ""
        dump(configuration, to: &dumped)
        #expect(!dumped.contains(fakeToken))
    }

    @Test("the tool's own settings keep no Leverage variable")
    func toolBaseEnvironment() throws {
        var values = environment()
        values["LEVERAGE_HELPER_TOKEN"] = "lvh_made_up_helper_token"
        let run = try RunnerConfiguration(environment: values, readSeatToken: { fakeToken }).run
        let tool = try #require(run.tool)
        #expect(run.parentEnvironment.keys.allSatisfy { !$0.hasPrefix("LEVERAGE_") })
        #expect(tool.toolEnvironment.keys.allSatisfy { !$0.hasPrefix("LEVERAGE_") })
    }

    // MARK: Milestone 3's inputs (plan §2.4, HD-9, HM-19)

    @Test("the credential the run is on is read; absent, the run has none")
    func credential() throws {
        let id = UUID()
        var values = environment()
        values["LEVERAGE_CREDENTIAL_ID"] = id.contractString
        #expect(try RunnerConfiguration(environment: values, readSeatToken: { fakeToken }).credentialID == id)
        #expect(try RunnerConfiguration(environment: environment(), readSeatToken: { fakeToken }).credentialID == nil)
        values["LEVERAGE_CREDENTIAL_ID"] = ""
        #expect(try RunnerConfiguration(environment: values, readSeatToken: { fakeToken }).credentialID == nil)
    }

    @Test("the seat's id, which scopes its kept mention costs, is read; absent, the run has none")
    func seat() throws {
        let id = UUID()
        var values = environment()
        values["LEVERAGE_SEAT_ID"] = id.contractString
        #expect(try RunnerConfiguration(environment: values, readSeatToken: { fakeToken }).seatID == id)
        #expect(try RunnerConfiguration(environment: environment(), readSeatToken: { fakeToken }).seatID == nil)
        #expect(refusal { $0["LEVERAGE_SEAT_ID"] = "seat-1" } == .notAnIdentifier("LEVERAGE_SEAT_ID"))
    }

    @Test("a credential that is not an id is refused")
    func credentialNotAnID() {
        #expect(refusal { $0["LEVERAGE_CREDENTIAL_ID"] = "cred-1" } == .notAnIdentifier("LEVERAGE_CREDENTIAL_ID"))
    }

    @Test("a builder reads the task to continue, a reviewer the review; neither, nothing")
    func continuing() throws {
        let taskID = UUID()
        let reviewID = UUID()
        var builder = environment()
        builder["LEVERAGE_CONTINUE_TASK_ID"] = taskID.contractString
        #expect(try RunnerConfiguration(environment: builder, readSeatToken: { fakeToken }).continuing == .task(taskID))
        var reviewer = environment(role: "reviewer")
        reviewer["LEVERAGE_CONTINUE_REVIEW_ID"] = reviewID.contractString
        #expect(try RunnerConfiguration(environment: reviewer, readSeatToken: { fakeToken }).continuing == .review(reviewID))
        #expect(try RunnerConfiguration(environment: environment(), readSeatToken: { fakeToken }).continuing == nil)
    }

    @Test("both works to continue, work of the other role, or a value that is not an id is refused")
    func continuingRefused() {
        let id = UUID().contractString
        #expect(refusal {
            $0["LEVERAGE_CONTINUE_TASK_ID"] = id
            $0["LEVERAGE_CONTINUE_REVIEW_ID"] = UUID().contractString
        } == .twoWorksToContinue)
        #expect(refusal { $0["LEVERAGE_CONTINUE_REVIEW_ID"] = id } == .workNotForRole("LEVERAGE_CONTINUE_REVIEW_ID"))
        #expect(refusal({ $0["LEVERAGE_CONTINUE_TASK_ID"] = id }, base: environment(role: "reviewer"))
                == .workNotForRole("LEVERAGE_CONTINUE_TASK_ID"))
        #expect(refusal { $0["LEVERAGE_CONTINUE_TASK_ID"] = "task-1" } == .notAnIdentifier("LEVERAGE_CONTINUE_TASK_ID"))
    }

    @Test("the probe needs no seat token and no role")
    func probeConfiguration() throws {
        var values = environment()
        values["LEVERAGE_SEAT_ROLE"] = nil
        let run = try RunConfiguration(environment: values)
        #expect(run.provider == .claude)
    }

    // Milestone 4: the planner and the orchestrator are run like a builder
    // (plan section 2.2, §0.1 fact 12), on any login, Gemini's included:
    // a job's run is the answering check, never agy's plan mode (fact 27).
    @Test("the planner and the orchestrator are run, on every login", arguments: ["planner", "orchestrator"])
    func jobRoles(role: String) throws {
        for provider in ["claude", "codex", "gemini", "grok"] {
            let values = environment(provider, role: role)
            let configuration = try RunnerConfiguration(environment: values, readSeatToken: { fakeToken })
            #expect(configuration.role.rawValue == role)
        }
    }

    @Test("a job role is started to continue no task and no review")
    func jobRoleContinues() {
        let task = UUID().contractString
        #expect(refusal({ $0["LEVERAGE_CONTINUE_TASK_ID"] = task }, base: environment(role: "orchestrator"))
            == .workNotForRole("LEVERAGE_CONTINUE_TASK_ID"))
        #expect(refusal({ $0["LEVERAGE_CONTINUE_REVIEW_ID"] = task }, base: environment(role: "planner"))
            == .workNotForRole("LEVERAGE_CONTINUE_REVIEW_ID"))
    }

    @Test("the arguments name a seat's run, the probe, the version, or eval with what follows it")
    func subcommands() {
        #expect(RunnerSubcommand(arguments: []) == .seat)
        #expect(RunnerSubcommand(arguments: ["probe"]) == .probe)
        #expect(RunnerSubcommand(arguments: ["--version"]) == .version)
        #expect(RunnerSubcommand(arguments: ["eval"]) == .eval([]))
        #expect(RunnerSubcommand(arguments: ["eval", "--inputs", "/tmp/in.jsonl", "--provider", "claude"])
            == .eval(["--inputs", "/tmp/in.jsonl", "--provider", "claude"]))
        #expect(RunnerSubcommand(arguments: ["evaluate"]) == .unknown("evaluate"))
    }
}
