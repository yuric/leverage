import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

/// opencode's translation (ADR 0024, FR-067 to FR-069, FR-077): its command
/// line per purpose, the prompt on standard input, the environment with the
/// key only in the tool's own, the reading of its JSON lines, the judging of
/// its error and retry lines by the provider's rules, the spend from the
/// catalog's prices, the ceiling stop, the unpriced refusal and the version
/// gate, and a run through `ProcessToolDriver` on the stand-in.
@Suite("opencode translation", .timeLimit(.minutes(Patience.minutes(2))))
struct OpenCodeTranslationTests {
    /// Made up, in the marker form every token test uses.
    static let token = "LVRG-TOKEN-0c0de0c0de01"
    static let marker = "LVRG-TOKEN-"
    static let model = "anthropic/claude-sonnet-5.5"
    static let endedAt = Date(timeIntervalSince1970: 1_795_000_000)

    final class Setup: Sendable {
        let folder: TemporaryFolder
        let tools: StandInTools
        let work: URL

        init() throws {
            folder = try TemporaryFolder(prefix: "leverage-opencode")
            tools = try StandIns.copy(into: folder.url)
            work = try folder.folder("work")
        }

        var support: URL { folder.path("support") }

        func environment(
            provider: String = "openrouter", model: String? = OpenCodeTranslationTests.model,
            ceiling: String? = nil, version: String? = "2.0.0-standin"
        ) -> [String: String] {
            var values = [
                "LEVERAGE_SEAT_TOKEN": "lvs_made_up_seat_token_never_for_a_tool",
                "LEVERAGE_SEAT_ROLE": "builder",
                "LEVERAGE_PROVIDER": provider,
                "LEVERAGE_CREDENTIAL_KIND": "api_token",
                "LEVERAGE_TOOL_PATH": tools.tool("opencode").path,
                "LEVERAGE_TOOL_DIR": tools.bin.path,
                "LEVERAGE_SUPPORT_DIR": support.path,
                "LEVERAGE_TOOL_TIMEOUT_SECONDS": "120",
                "HOME": folder.url.path,
                "TMPDIR": folder.url.path,
                "LANG": "en_US.UTF-8",
                "USER": "standin",
                "OPENROUTER_API_KEY": "another provider's key, never for the tool",
                "XDG_CONFIG_HOME": "/the/owner/config",
            ]
            values["LEVERAGE_MODEL"] = model
            values["LEVERAGE_RUN_SPEND_CEILING"] = ceiling
            values["LEVERAGE_TOOL_VERSION"] = version
            return values
        }

        /// The run's configuration with the token read as the runner reads
        /// it, and its run folder made as `main` makes it.
        func run(
            provider: String = "openrouter", model: String? = OpenCodeTranslationTests.model, ceiling: String? = nil
        ) throws -> RunConfiguration {
            let run = try RunConfiguration(
                environment: environment(provider: provider, model: model, ceiling: ceiling),
                readProviderToken: { ProviderSecret(OpenCodeTranslationTests.token) })
            try RunFolders.create(try #require(run.runFolder))
            return run
        }

        func driver(_ run: RunConfiguration) throws -> ProcessToolDriver {
            guard case .cliTool(let tool) = run.runtime else { throw SetupError() }
            return ProcessToolDriver(run: run, tool: tool)
        }

        /// Every file under the test's folder that holds the token's value.
        func filesHoldingTheToken() throws -> [String] {
            let files = FileManager.default.enumerator(at: folder.url, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL } ?? []
            let token = Data(OpenCodeTranslationTests.token.utf8)
            return files.filter { file in
                (try? Data(contentsOf: file)).map { $0.range(of: token) != nil } ?? false
            }.map(\.path)
        }
    }

    struct SetupError: Error {}

    static let buildPrompt = "Work on criterion 1. End with LEVERAGE-EVIDENCE: <where> or LEVERAGE-CANNOT: <why>."

    // MARK: Command line and environment

    @Test("the command line per purpose: build on leverage-build, the rest read-only, never --auto or the prompt",
          arguments: ToolPurpose.allCases)
    func commandLine(purpose: ToolPurpose) throws {
        let setup = try Setup()
        let run = try setup.run()
        let driver = try setup.driver(run)
        let request = driver.subprocess(
            for: ToolRunRequest(prompt: Self.buildPrompt, folder: setup.work, purpose: purpose), outputFile: nil)
        let agent = purpose == .build ? "leverage-build" : "leverage-readonly"
        #expect(request.arguments == [
            "run", "--standalone", "--format", "json", "--model", "leverage/\(Self.model)", "--agent", agent,
        ])
        #expect(request.workingDirectory == setup.work.path)
        #expect(!request.arguments.joined().contains("criterion"))
        #expect(!request.arguments.contains("--auto"))
        #expect(driver.translation.promptOnStandardInput)
    }

    @Test("the environment: the allow-list, the run's folders, the switches, the inline configuration and the key")
    func environment() throws {
        let setup = try Setup()
        let run = try setup.run()
        let tool = try #require(run.tool)
        let runFolder = try #require(run.runFolder).path
        let request = try setup.driver(run).subprocess(
            for: ToolRunRequest(prompt: Self.buildPrompt, folder: setup.work, purpose: .build), outputFile: nil)
        let environment = request.environment

        #expect(environment["LEVERAGE_OPENCODE_API_KEY"] == Self.token)
        // Only the child: never the tool's shared settings, the runner's
        // own variables or another provider's key.
        #expect(tool.toolEnvironment["LEVERAGE_OPENCODE_API_KEY"] == nil)
        #expect(!tool.toolEnvironment.values.contains { $0.contains(Self.marker) })
        #expect(!run.parentEnvironment.values.contains { $0.contains(Self.marker) })
        #expect(environment["OPENROUTER_API_KEY"] == nil)
        #expect(environment.keys.filter { $0.hasPrefix("LEVERAGE_") } == ["LEVERAGE_OPENCODE_API_KEY"])
        #expect(environment.filter { $0.value.contains(Self.marker) }.keys.sorted() == ["LEVERAGE_OPENCODE_API_KEY"])

        for (variable, name) in [
            ("XDG_CONFIG_HOME", "config"), ("XDG_DATA_HOME", "data"), ("XDG_CACHE_HOME", "cache"),
            ("XDG_STATE_HOME", "state"),
        ] {
            #expect(environment[variable] == "\(runFolder)/\(name)", "\(variable)")
        }
        #expect(environment["OPENCODE_DB"] == ":memory:")
        for name in [
            "OPENCODE_DISABLE_PROJECT_CONFIG", "OPENCODE_DISABLE_CLAUDE_CODE", "OPENCODE_DISABLE_MODELS_FETCH",
            "OPENCODE_DISABLE_AUTOUPDATE",
        ] {
            #expect(environment[name] == "1", "\(name)")
        }

        let content = try #require(environment["OPENCODE_CONFIG_CONTENT"])
        #expect(!content.contains(Self.marker))
        let config = try #require(try JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        let leverage = try #require((config["providers"] as? [String: Any])?["leverage"] as? [String: Any])
        #expect(leverage["package"] as? String == "@opencode/ai/providers/openai-compatible")
        #expect(leverage["env"] as? [String] == ["LEVERAGE_OPENCODE_API_KEY"])
        #expect((leverage["settings"] as? [String: Any])?["baseURL"] as? String
            == Provider.openrouter.descriptor.api?.chatBaseURL?.value.absoluteString)
        let models = try #require(leverage["models"] as? [String: Any])
        #expect(Array(models.keys) == [Self.model])
        let agents = try #require(config["agents"] as? [String: Any])
        #expect(Set(agents.keys) == ["leverage-build", "leverage-readonly"])
        let readOnly = try #require((agents["leverage-readonly"] as? [String: Any])?["permissions"] as? [[String: String]])
        #expect(readOnly.first == ["action": "*", "resource": "*", "effect": "deny"])
        #expect(Set(readOnly.filter { $0["effect"] == "allow" }.compactMap { $0["action"] })
            == ["read", "glob", "grep", "list"])
        #expect(config["share"] as? String == "disabled")
        #expect(config["update"] as? String == "disable")
        for key in ["snapshots", "lsp", "automations"] {
            #expect(config[key] as? Bool == false, "\(key)")
        }
    }

    @Test("a login's tool environment is unchanged by the translation protocol")
    func loginsUnchanged() throws {
        let translation = HarnessTranslations.translation(for: .claudeCode)
        #expect(!translation.promptOnStandardInput)
        #expect(translation.watch(line: Data(#"{"type":"step_finish"}"#.utf8)) == .nothing)
        #expect(translation.refusal(toolVersion: nil) == nil)
    }

    // MARK: Reading the output

    static func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    static func step(_ reason: String, input: Int, output: Int, reasoning: Int = 0, read: Int = 0, write: Int = 0)
        -> String {
        line([
            "type": "step_finish",
            "part": [
                "type": "step-finish", "reason": reason, "cost": 42.0,
                "tokens": ["input": input, "output": output, "reasoning": reasoning, "cache": ["read": read, "write": write]],
            ],
        ])
    }

    static func text(_ text: String) -> String { line(["type": "text", "part": ["type": "text", "text": text]]) }
    static let stepStart = line(["type": "step_start", "part": ["type": "step-start"]])

    @Test("a normal run: the answer is the text of the last stop step, and the usage sums every step")
    func normalRun() throws {
        let output = [
            Self.stepStart, Self.text("Let me look."), Self.step("tool-calls", input: 2100, output: 40),
            Self.stepStart, Self.text("All done."), Self.text("LEVERAGE-EVIDENCE: proof.txt"),
            Self.step("stop", input: 2300, output: 12, reasoning: 8, read: 2048, write: 16),
        ].joined(separator: "\n") + "\n"
        let answer = try OpenCodeTranslation(provider: .openrouter).read(standardOutput: Data(output.utf8), outputFile: nil)
        #expect(answer.text == "All done.\nLEVERAGE-EVIDENCE: proof.txt")
        #expect(answer.usage == RunUsage(inputTokens: 4400, outputTokens: 60, cacheReadTokens: 2048, cacheWriteTokens: 16))
        // opencode's own cost is never read.
        #expect(answer.usage.cost == nil)
    }

    @Test("an error line fails the run, and a run with no stop step has no answer")
    func errorAndUnfinished() {
        let translation = OpenCodeTranslation(provider: .openrouter)
        let error = Self.stepStart + "\n" + #"{"type":"error","error":{"type":"provider.auth","status":401}}"#
        #expect(throws: ToolFailure.reportedError) {
            try translation.read(standardOutput: Data(error.utf8), outputFile: nil)
        }
        let unfinished = [Self.stepStart, Self.text("Thinking"), Self.step("tool-calls", input: 1, output: 1)]
            .joined(separator: "\n")
        #expect(throws: ToolFailure.unreadableOutput) {
            try translation.read(standardOutput: Data(unfinished.utf8), outputFile: nil)
        }
    }

    @Test("a step_finish line is usage, a retry line with 429 or 402 stops the run, any other line is nothing")
    func watching() {
        let translation = OpenCodeTranslation(provider: .openrouter)
        #expect(translation.watch(line: Data(Self.step("tool-calls", input: 5, output: 6, reasoning: 1).utf8))
            == .usage(RunUsage(inputTokens: 5, outputTokens: 7)))
        for status in [429, 402] {
            let retry = #"{"type":"retry","attempt":1,"error":{"type":"provider.rate-limit","status":\#(status)}}"#
            #expect(translation.watch(line: Data(retry.utf8)) == .stopNow, "\(status)")
        }
        let internalError = #"{"type":"retry","attempt":1,"error":{"type":"provider.internal","status":503}}"#
        #expect(translation.watch(line: Data(internalError.utf8)) == .nothing)
        #expect(translation.watch(line: Data(Self.text("step_finish 429").utf8)) == .nothing)
        #expect(translation.watch(line: Data("not json".utf8)) == .nothing)
    }

    // MARK: Outcomes (FR-067)

    static func errorLine(status: Int, body: String, retryAfterMs: Int? = nil, kind: String = "error") -> String {
        var error: [String: Any] = [
            "type": "provider.auth", "message": "Provider request failed", "status": status,
            "response": ["body": body],
        ]
        error["retryAfterMs"] = retryAfterMs
        return line(["type": kind, "error": error])
    }

    static func record(_ stdout: String, exit: Int32 = 1, endedBy: SubprocessEnd? = nil) -> RunEvidence {
        .process(ToolRunRecord(
            termination: .exited(exit), standardOutput: Data((stdout + "\n").utf8), standardError: Data(),
            endedBy: endedBy))
    }

    @Test("a 401 signs out, a 402 with the provider's code is a spend limit, a 429 is rate limited, a bare 403 fails")
    func outcomes() {
        let openrouter = OpenCodeTranslation(provider: .openrouter)
        let openai = OpenCodeTranslation(provider: .openaiApi)
        let spend = RunOutcome.limit(window: .spend, resetAt: nil)
        let cases: [(OpenCodeTranslation, String, RunOutcome)] = [
            (openrouter, Self.errorLine(status: 401, body: #"{"error":{"code":401}}"#), .signedOut),
            (openrouter, Self.errorLine(status: 402, body: #"{"error":{"code":402}}"#), spend),
            (openrouter, Self.errorLine(status: 402, body: "{}"), .failed),
            (openrouter, Self.errorLine(status: 429, body: "{}", retryAfterMs: 1500), .rateLimited),
            (openrouter, Self.errorLine(status: 403, body: #"{"error":{"code":403}}"#), .failed),
            (openai, Self.errorLine(status: 429, body: #"{"error":{"code":"insufficient_quota"}}"#), spend),
            (openai, Self.errorLine(status: 429, body: #"{"error":{"type":"insufficient_quota"}}"#), spend),
            (openai, Self.errorLine(status: 429, body: #"{"error":{"code":"rate_limit_exceeded"}}"#), .rateLimited),
            (openai, Self.errorLine(status: 403, body: #"{"error":{"code":"unsupported_country_region_territory"}}"#),
             .failed),
            (openai, Self.errorLine(status: 500, body: "{}"), .failed),
        ]
        for (translation, stdout, expected) in cases {
            #expect(translation.outcome(of: Self.record(stdout), at: Self.endedAt) == expected, "\(stdout)")
        }
    }

    @Test("an error code over 64 bytes is not kept, so it matches no rule; nothing else of the body is kept")
    func boundedFields() throws {
        let long = String(repeating: "x", count: 65)
        let body = #"{"error":{"code":"\#(long)","type":"insufficient_quota","message":"secret-ish words"}}"#
        let error = try #require(try JSONSerialization.jsonObject(
            with: Data(Self.errorLine(status: 429, body: body, retryAfterMs: 1500).utf8)) as? [String: Any])
        let record = try #require(OpenCodeTranslation.record(of: error["error"], provider: .openaiApi))
        #expect(record.status == 429)
        #expect(record.errorCode == nil)
        #expect(record.errorType == "insufficient_quota")
        #expect(record.headers == ["retry-after": "2"])
        #expect(!"\(record)".contains("secret-ish"))
        let bounded = Self.errorLine(status: 401, body: #"{"error":{"code":"\#(long)"}}"#)
        // A 401 needs no code: it still signs out.
        #expect(OpenCodeTranslation(provider: .openaiApi).outcome(of: Self.record(bounded), at: Self.endedAt)
            == .signedOut)
    }

    @Test("a retry line is judged only when the runner stopped the tool for it")
    func retryLines() {
        let translation = OpenCodeTranslation(provider: .openaiApi)
        let retry = Self.errorLine(status: 429, body: #"{"error":{"code":"insufficient_quota"}}"#, kind: "retry")
        #expect(translation.outcome(of: Self.record(retry, exit: 143, endedBy: .stop), at: Self.endedAt)
            == .limit(window: .spend, resetAt: nil))
        // A retry line in a run that went on and ended by itself is not its end.
        #expect(translation.outcome(of: Self.record(retry, exit: 1), at: Self.endedAt) == .failed)
        // A 5xx retry is never a reason to stop.
        let internalError = Self.errorLine(status: 503, body: "{}", kind: "retry")
        #expect(translation.outcome(of: Self.record(internalError, exit: 143, endedBy: .stop), at: Self.endedAt)
            == .failed)
    }

    @Test("an error line in a run cut off, killed, or with no provider, and opencode's own labels, decide nothing")
    func guards() {
        let signedOut = Self.errorLine(status: 401, body: "{}")
        let translation = OpenCodeTranslation(provider: .openrouter)
        #expect(translation.outcome(of: Self.record(signedOut, endedBy: .timeLimit), at: Self.endedAt) == .failed)
        #expect(translation.outcome(of: .process(ToolRunRecord(
            termination: .signaled(9), standardOutput: Data(signedOut.utf8), standardError: Data())), at: Self.endedAt)
            == .failed)
        #expect(OpenCodeTranslation(provider: nil).outcome(of: Self.record(signedOut), at: Self.endedAt) == .failed)
        // opencode calls a bare 403 `provider.auth`: never read.
        let labelled = #"{"type":"error","error":{"type":"provider.auth","status":403,"response":{"body":"{}"}}}"#
        #expect(translation.outcome(of: Self.record(labelled), at: Self.endedAt) == .failed)
        // An assistant's text that talks of a 401 is never read.
        #expect(translation.outcome(of: Self.record(Self.text("HTTP 401 Unauthorized")), at: Self.endedAt) == .failed)
        let reply = HTTPReplyRecord(status: 401, headers: [:], allowedHeaders: [], errorCode: nil, errorType: nil)
        #expect(translation.outcome(of: .http(reply), at: Self.endedAt) == .failed)
    }

    // MARK: Spend (FR-077)

    @Test("spend is each request priced on its own, the long-prompt tier for the whole request that reaches it")
    func spendSum() throws {
        let price = try #require(ModelCatalog.tokenEntry(for: .openaiApi)?.model("gpt-6.2-sol")?.price)
        let pricing = RunPricing(price: price)
        // 130,000 prompt tokens: 100,000 x 2 + 1,500 x 10 + 20,000 x 0.10 + 10,000 x 2.50.
        let short = RunUsage(inputTokens: 100_000, outputTokens: 1_500, cacheReadTokens: 20_000, cacheWriteTokens: 10_000)
        #expect(pricing.spend(of: short) == Decimal(string: "0.242"))
        // 272,001 prompt tokens: the long tier, 250,000 x 4 + 2,000 x 15 + 20,000 x 0.20 + 2,001 x 5.
        let long = RunUsage(inputTokens: 250_000, outputTokens: 2_000, cacheReadTokens: 20_000, cacheWriteTokens: 2_001)
        #expect(pricing.spend(of: long) == Decimal(string: "1.044005"))

        let output = [
            Self.step("tool-calls", input: 100_000, output: 1_000, reasoning: 500, read: 20_000, write: 10_000),
            Self.step("stop", input: 250_000, output: 2_000, read: 20_000, write: 2_001),
        ].joined(separator: "\n")
        let translation = OpenCodeTranslation(provider: .openaiApi)
        #expect(pricing.spend(ofOutput: Data(output.utf8), translation: translation) == Decimal(string: "1.286005"))

        // A cache write with no stated price counts at the input price.
        let grok = try #require(ModelCatalog.tokenEntry(for: .openrouter)?.model("x-ai/grok-4.7")?.price)
        #expect(grok.rates.cacheWrite == nil)
        #expect(RunPricing(price: grok).spend(of: RunUsage(inputTokens: 1_000, cacheWriteTokens: 1_000))
            == Decimal(string: "0.004"))
    }

    @Test("a meter reaches its ceiling at the request that brings the spend to it, and never without one")
    func meter() throws {
        let price = try #require(ModelCatalog.tokenEntry(for: .openrouter)?.model(Self.model)?.price)
        var meter = SpendMeter(pricing: RunPricing(price: price), ceiling: Decimal(string: "4.00"))
        meter.add(RunUsage(inputTokens: 1_000_000))
        #expect(!meter.reachedCeiling)
        meter.add(RunUsage(inputTokens: 1_000_000))
        #expect(meter.reachedCeiling)
        #expect(meter.spend == 4)
        var unbounded = SpendMeter(pricing: RunPricing(price: price), ceiling: nil)
        unbounded.add(RunUsage(inputTokens: 100_000_000))
        #expect(!unbounded.reachedCeiling)
    }

    @Test("a cost report says run_ceiling_reached only when it was")
    func costReport() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let plain = String(decoding: try encoder.encode(ReportCostRequest(tokens: 3, spend: 0)), as: UTF8.self)
        #expect(plain == #"{"spend":0,"tokens":3}"#)
        let stopped = try encoder.encode(ReportCostRequest(tokens: 3, spend: Decimal(string: "2.5")!, runCeilingReached: true))
        #expect(String(decoding: stopped, as: UTF8.self) == #"{"run_ceiling_reached":true,"spend":2.5,"tokens":3}"#)
    }

    // MARK: Refusals before any tool starts

    @Test("a token run on a model with no price, no model, or a login of a token provider is refused")
    func unpricedRefusal() throws {
        let setup = try Setup()
        let token = { ProviderSecret(Self.token) }
        #expect(throws: RunnerConfigurationError.unpricedModel(provider: .openrouter, model: "made-up/model")) {
            try RunConfiguration(environment: setup.environment(model: "made-up/model"), readProviderToken: token)
        }
        #expect(throws: RunnerConfigurationError.noTokenModel(.openrouter)) {
            try RunConfiguration(environment: setup.environment(model: nil), readProviderToken: token)
        }
        // A model the catalog prices for another provider is not this one's.
        #expect(throws: RunnerConfigurationError.unpricedModel(provider: .openaiApi, model: Self.model)) {
            try RunConfiguration(environment: setup.environment(provider: "openai_api"), readProviderToken: token)
        }
        var login = setup.environment()
        login["LEVERAGE_CREDENTIAL_KIND"] = "login"
        #expect(throws: RunnerConfigurationError.credentialKindNotProviders(provider: .openrouter, kind: .login)) {
            try RunConfiguration(environment: login, readProviderToken: token)
        }
        for ceiling in ["0", "0.00", "-1", "two", "1e3", "123456789", "1.1234567"] {
            #expect(throws: RunnerConfigurationError.invalidSpendCeiling(ceiling)) {
                try RunConfiguration(environment: setup.environment(ceiling: ceiling), readProviderToken: token)
            }
        }
        let run = try RunConfiguration(environment: setup.environment(ceiling: "2.00"), readProviderToken: token)
        #expect(run.spendCeiling == 2)
        #expect(run.pricing != nil)
        #expect(try RunConfiguration(environment: setup.environment(), readProviderToken: token).spendCeiling == nil)
    }

    @Test("opencode before 2, or a version that cannot be read, is refused", arguments: [
        ("2.4.3", true), ("opencode 2.4.3", true), ("v2.0.0", true), ("2.0.0-standin", true), ("10.1", true),
        ("1.19.6", false), ("opencode 1.19.6", false), ("local", false), ("", false),
    ])
    func versionGate(version: String, accepted: Bool) throws {
        let translation = OpenCodeTranslation(provider: .openrouter)
        #expect((translation.refusal(toolVersion: version) == nil) == accepted)
        let setup = try Setup()
        var values = setup.environment()
        values["LEVERAGE_TOOL_VERSION"] = version
        let read = { ProviderSecret(Self.token) }
        if accepted {
            _ = try RunConfiguration(environment: values, readProviderToken: read)
        } else {
            #expect(throws: RunnerConfigurationError.self) { try RunConfiguration(environment: values, readProviderToken: read) }
        }
        #expect(translation.refusal(toolVersion: nil) != nil)
        #expect(translation.refusal(toolVersion: "1.19.6")?.contains("opencode 1.x") == true)
    }

    // MARK: Through the driver, on the stand-in

    @Test("a build through ProcessToolDriver on the stand-in: the answer, its usage and spend, and the token nowhere")
    func standInRun() async throws {
        let setup = try Setup()
        let run = try setup.run()
        let driver = try setup.driver(run)

        let result = try await driver.execute(prompt: Self.buildPrompt, in: setup.work, purpose: .build)

        guard case .answered(let answer) = result else {
            Issue.record("the run did not answer: \(result)")
            return
        }
        #expect(answer.text.hasPrefix("LEVERAGE-EVIDENCE: criterion-1.txt"))
        #expect(answer.usage == RunUsage(inputTokens: 4400, outputTokens: 60, cacheReadTokens: 2048))
        // Sonnet: 2,100 x 2 + 40 x 10, then 2,300 x 2 + 20 x 10 + 2,048 x 0.10; the stand-in's own
        // cost (99 dollars a step) is never read.
        #expect(answer.spend == Decimal(string: "0.0096048"))

        let call = try #require(try setup.tools.calls().last)
        #expect(call.tool == "opencode")
        #expect(call.argv == ["run", "--standalone", "--format", "json", "--model", "leverage/\(Self.model)",
                              "--agent", "leverage-build"])
        // The stand-in records only that the key was there.
        #expect(call.env["LEVERAGE_OPENCODE_API_KEY"] == "[token]")
        #expect(call.env["OPENROUTER_API_KEY"] == nil)
        #expect(call.cwd.hasSuffix("/work"))
        #expect(!call.argv.contains { $0.contains(Self.marker) })
        // No argument, no runner variable and no file under the test's
        // folder, the support folder and the run's folder included, holds it.
        #expect(!run.parentEnvironment.values.contains { $0.contains(Self.marker) })
        #expect(try setup.filesHoldingTheToken() == [])
        var dumped = ""
        dump(run, to: &dumped)
        #expect(!dumped.contains(Self.marker))
    }

    /// Every token provider the contract says opencode runs. A provider added
    /// by data alone (FR-076, scripts/made_up_provider_check.py) is in it
    /// with no edit here.
    static let tokenProviders: [Provider] = Provider.allCases.filter {
        $0.kind == .apiToken && ProviderTables.generated.harness(for: $0)?.harness == .opencode
    }

    @Test("every token provider's build through ProcessToolDriver on the stand-in reaches an answer, priced by its own model",
          arguments: tokenProviders)
    func standInRunEveryTokenProvider(_ provider: Provider) async throws {
        let model = try #require(
            ModelCatalog.tokenEntry(for: provider)?.models.first { $0.supportsTools }, "\(provider.rawValue): a priced model")
        let setup = try Setup()
        let run = try setup.run(provider: provider.rawValue, model: model.id)
        let driver = try setup.driver(run)

        let result = try await driver.execute(prompt: Self.buildPrompt, in: setup.work, purpose: .build)

        guard case .answered(let answer) = result else {
            Issue.record("\(provider.rawValue): the run did not answer: \(result)")
            return
        }
        #expect(answer.text.hasPrefix("LEVERAGE-EVIDENCE: criterion-1.txt"), "\(provider.rawValue)")
        #expect(answer.usage == RunUsage(inputTokens: 4400, outputTokens: 60, cacheReadTokens: 2048))
        // The stand-in's two requests, each at the model's own rates (reasoning tokens count as output);
        // the stand-in's cost of 99 dollars a step is never read.
        let rates = model.price.rates
        let first = Decimal(2100) * rates.input + Decimal(40) * rates.output
        let second = Decimal(2300) * rates.input + Decimal(20) * rates.output + Decimal(2048) * rates.cacheRead
        #expect(answer.spend == (first + second) / 1_000_000, "\(provider.rawValue)")

        let call = try #require(try setup.tools.calls().last)
        #expect(call.tool == "opencode")
        #expect(call.argv == ["run", "--standalone", "--format", "json", "--model", "leverage/\(model.id)",
                              "--agent", "leverage-build"], "\(provider.rawValue)")
        #expect(call.env["LEVERAGE_OPENCODE_API_KEY"] == "[token]", "\(provider.rawValue)")
        #expect(try setup.filesHoldingTheToken() == [], "\(provider.rawValue)")
    }

    @Test("an error line the stand-in plays is a failure the provider's rules judge, and no log line holds the token")
    func standInErrorLine() async throws {
        let setup = try Setup()
        try setup.tools.write(scenario: StandInScenario(directives: [
            .reply("opencode/openrouter/run-signed-out.json", tool: "opencode", account: nil, onPrompt: 1),
        ]))
        let run = try setup.run()
        let driver = try setup.driver(run)
        let lines = LogLines()
        let interruption = Interruption(
            provider: run.provider, hasCredential: true, waits: [], log: lines.log)

        let result = try await interruption.run(for: .task(UUID())) {
            try await driver.execute(prompt: Self.buildPrompt, in: setup.work, purpose: .build)
        }

        guard case .accountStopped(let report) = result else {
            Issue.record("not a sign-out: \(result)")
            return
        }
        #expect(report.kind == .signedOut)
        #expect(!lines.lines.isEmpty)
        #expect(lines.lines.allSatisfy { !$0.contains(Self.marker) && !$0.contains("LVRG-REPLY-") })
        #expect(try setup.filesHoldingTheToken() == [])
    }

    struct Retried: Sendable, CustomTestStringConvertible {
        let provider: String
        let reply: String
        let expect: RunOutcome
        var testDescription: String { reply }
    }

    @Test("a retry line with 429 stops the stand-in at once, and the provider's rules judge it", arguments: [
        Retried(provider: "openai_api", reply: "opencode/openai_api/run-rate-limited.json", expect: .rateLimited),
        Retried(provider: "openai_api", reply: "opencode/openai_api/run-limit-spend.json",
                expect: .limit(window: .spend, resetAt: nil)),
        Retried(provider: "openrouter", reply: "opencode/openrouter/run-limit-spend.json",
                expect: .limit(window: .spend, resetAt: nil)),
    ])
    func standInRetry(_ case_: Retried) async throws {
        let setup = try Setup()
        try setup.tools.write(scenario: StandInScenario(directives: [
            .reply(case_.reply, tool: "opencode", account: nil, onPrompt: 1, asRetry: true),
        ]))
        let model = case_.provider == "openai_api" ? "gpt-6.2-sol" : Self.model
        let run = try setup.run(provider: case_.provider, model: model)
        let driver = try setup.driver(run)

        let started = ContinuousClock.now
        let result = try await driver.execute(prompt: Self.buildPrompt, in: setup.work, purpose: .build)

        // The stand-in waits ten minutes as opencode would; the run does not.
        #expect(ContinuousClock.now - started < .seconds(Patience.seconds(30)))
        guard case .failed(.reportedError, let evidence?) = result else {
            Issue.record("not a stopped run with its record: \(result)")
            return
        }
        #expect(driver.translation.outcome(of: evidence, at: Date()) == case_.expect)
    }

    @Test("a run whose spend reaches the ceiling is stopped mid-run and fails with its tokens and spend")
    func ceilingStop() async throws {
        let setup = try Setup()
        // Each tool step is 1,000,000 input tokens of Sonnet: 2 dollars.
        try setup.tools.write(scenario: StandInScenario(
            opencodeToolSteps: 200, opencodeStepTokens: .init(input: 1_000_000, output: 0),
            opencodeStepSeconds: 0.2))
        let run = try setup.run(ceiling: "5.00")
        let driver = try setup.driver(run)

        let started = ContinuousClock.now
        let result = try await driver.execute(prompt: Self.buildPrompt, in: setup.work, purpose: .build)

        // Two hundred steps would take forty seconds, and the answer would come.
        #expect(ContinuousClock.now - started < .seconds(Patience.seconds(30)))
        guard case .failed(.spendCeilingReached(let tokens, let spend), nil) = result else {
            Issue.record("not stopped at the ceiling: \(result)")
            return
        }
        #expect(spend >= 6)
        #expect(spend < 400)
        #expect(tokens >= 3_000_000)
        #expect(!FileManager.default.fileExists(atPath: setup.work.appendingPathComponent("criterion-1.txt").path))
    }

    @Test("no ceiling, no stop: the same run answers")
    func noCeiling() async throws {
        let setup = try Setup()
        try setup.tools.write(scenario: StandInScenario(
            opencodeToolSteps: 4, opencodeStepTokens: .init(input: 1_000_000, output: 0)))
        let run = try setup.run()
        let result = try await setup.driver(run).execute(prompt: Self.buildPrompt, in: setup.work, purpose: .build)
        guard case .answered(let answer) = result else {
            Issue.record("the run did not answer: \(result)")
            return
        }
        #expect(answer.spend > 8)
    }
}
