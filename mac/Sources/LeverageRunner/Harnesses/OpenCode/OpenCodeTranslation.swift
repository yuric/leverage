import Foundation
import LeverageKit

/// opencode, the harness `opencode` (ADR 0024, PRD FR-068): an API token on
/// a provider's OpenAI-compatible chat endpoint. Its command line, its
/// environment, the reading of its output, and its judging of a failed
/// request by the provider's `http_outcomes` (FR-067). Every fact is from
/// the opencode spike (docs/research/multi-provider-architecture/research/
/// opencode-spike.md), read in opencode's source at release 2.4.3 and not
/// run; the stand-in plays the shapes it records.
///
/// `opencode run --standalone --format json --model leverage/<model>
/// --agent leverage-build|leverage-readonly` in the work folder, with the
/// prompt on standard input, which is then closed (ADR 0024 item 2; spike,
/// section 1: a never-closed input blocks the run). `--standalone` keeps the
/// run off a background opencode service with the owner's own settings and
/// keys. A build, which also carries out an approved outward action, runs
/// `leverage-build`; a check, a job and a review run `leverage-readonly`.
/// `--auto` is never passed, so a permission that asks is refused and the
/// run never waits on a person (spike, section 6). No effort is passed: a
/// token model in the catalog names no variant.
///
/// The answer is the `text` parts of the last step that finished with
/// reason `stop`; the usage is the sum of every `step_finish`'s tokens, and
/// opencode's own `cost` is never read (ADR 0024 item 15; spike, section 2).
///
/// Detection reads only opencode's own `error` line and a `retry` line,
/// never a `text` part: the status, `retryAfterMs`, and `error.code` and
/// `error.type` from the response body, each of at most 64 bytes, make an
/// `HTTPReplyRecord`, and the provider's `http_outcomes` decide (ADR 0024
/// items 10 and 11). opencode's own labels, which call every 403 an
/// authentication failure, are never read. A `retry` line whose status is
/// 429 or 402 stops the tool at once, so a Handoff is not delayed by its
/// own retries. A failure with no such line is `failed`.
///
/// A mention reply or a recommendation (FR-131) runs `leverage-readonly`
/// with this translation's whole environment, its own state folders, the
/// switches and the inline configuration: best-effort isolation, which the
/// owner accepted on 2026-12-03. System configuration, managed settings,
/// plugins and hooks still load; isolation is not verified.
struct OpenCodeTranslation: IsolatedHarnessTranslation {
    /// The credential's provider, whose rules judge a failed request.
    let provider: Provider?

    func isolatedArguments(_ input: TranslationInput) -> [String] {
        arguments(input.with(purpose: .check))
    }

    func isolatedEnvironment(_ input: TranslationInput, tool: ToolSettings) -> [String: String] {
        environment(input, tool: tool)
    }

    /// The model's provider name in opencode's configuration.
    static let providerName = "leverage"
    static let buildAgent = "leverage-build"
    static let readOnlyAgent = "leverage-readonly"
    /// Release 2 renamed the flags and configuration keys this translation
    /// uses (spike, Pin): 1.x is refused.
    static let minimumMajorVersion = 2

    var usesOutputFile: Bool { false }
    var promptOnStandardInput: Bool { true }

    func arguments(_ input: TranslationInput) -> [String] {
        var arguments = ["run", "--standalone", "--format", "json"]
        if let model = input.model { arguments += ["--model", "\(Self.providerName)/\(model)"] }
        return arguments + ["--agent", Self.agent(for: input.purpose)]
    }

    static func agent(for purpose: ToolPurpose) -> String {
        purpose == .build ? buildAgent : readOnlyAgent
    }

    // MARK: Environment

    /// The allow-listed environment, the run's own state folders, the
    /// isolation switches, the inline configuration, and the key variable,
    /// which only this environment holds (FR-069, ADR 0024 items 3, 4, 8).
    func environment(_ input: TranslationInput, tool: ToolSettings) -> [String: String] {
        var environment = tool.toolEnvironment
        // Every XDG root opencode reads, with its database, its shell
        // output, its unpacked pty helper and its service registration, goes
        // into the run's own 0700 folder (spike, section 5, global-roots.ts
        // L4-L19).
        if let runFolder = input.runFolder {
            for (variable, name) in Self.stateFolders {
                environment[variable] = (runFolder as NSString).appendingPathComponent(name)
            }
        }
        // server-process.ts L114-L140: no session database on disk, no
        // project opencode.json, .opencode, .claude or AGENTS.md, no
        // CLAUDE.md, no models.dev fetch, no update check.
        environment["OPENCODE_DB"] = ":memory:"
        environment["OPENCODE_DISABLE_PROJECT_CONFIG"] = "1"
        environment["OPENCODE_DISABLE_CLAUDE_CODE"] = "1"
        environment["OPENCODE_DISABLE_MODELS_FETCH"] = "1"
        environment["OPENCODE_DISABLE_AUTOUPDATE"] = "1"
        // The inline configuration outranks a repository's own, and writes
        // nothing to disk (config.ts L366-L407). It holds no secret.
        environment["OPENCODE_CONFIG_CONTENT"] = Self.configuration(
            provider: input.provider, model: input.model, subagentsOff: input.subagentsOff == .buildAgentDenyRule)
        if let variable = Harness.opencode.descriptor.tool?.keyVariable?.value {
            environment.merge(tool.keyEnvironment(variable: variable)) { _, key in key }
        }
        return environment
    }

    /// The XDG variables and their folders under the run's folder.
    static let stateFolders: [(String, String)] = [
        ("XDG_CONFIG_HOME", "config"), ("XDG_DATA_HOME", "data"), ("XDG_CACHE_HOME", "cache"),
        ("XDG_STATE_HOME", "state"),
    ]

    /// `OPENCODE_CONFIG_CONTENT`: opencode 2's keys (spike, sections 4 to 6).
    /// One provider, `leverage`, on the openai-compatible package at the
    /// provider's chat base address, with the one model and the key read
    /// from `LEVERAGE_OPENCODE_API_KEY` by name (provider.ts L38-L43, the
    /// schema's `providers`, `settings` and `models`, config/provider.ts
    /// L113-L122); two agents (config/agent.ts L11-L26), whose ordered
    /// permission rules end with the last match winning; and sharing,
    /// updates, snapshots, LSP and automations off (config.ts L42-L70).
    ///
    /// With `subagentsOff`, `leverage-build` also denies the `subagent`
    /// action (FR-221; spike, sections 6 and 10). The rule is read from
    /// opencode's documentation only, and the runner asks for it only once
    /// the descriptor's `subagent_off` has a probe's evidence
    /// (`SubagentPolicy`).
    static func configuration(provider: Provider?, model: String?, subagentsOff: Bool = false) -> String {
        var leverage: [String: Any] = [
            "name": "Leverage",
            "package": "@opencode/ai/providers/openai-compatible",
            "env": [Harness.opencode.descriptor.tool?.keyVariable?.value ?? "LEVERAGE_OPENCODE_API_KEY"],
        ]
        if let base = provider?.descriptor.api?.chatBaseURL?.value {
            leverage["settings"] = ["baseURL": base.absoluteString]
        }
        if let model {
            // capabilities.tools is set because its default for a custom
            // model is not known (model.ts L82-L83); the catalog admits only
            // models that support tools.
            leverage["models"] = [model: ["modelID": model, "capabilities": ["tools": true]]]
        }
        func rule(_ action: String, _ resource: String, _ effect: String) -> [String: String] {
            ["action": action, "resource": resource, "effect": effect]
        }
        let configuration: [String: Any] = [
            "providers": [providerName: leverage],
            "agents": [
                // Deny everything, then allow only reading the work folder;
                // never a .env file or a folder outside it (spike, section 6).
                readOnlyAgent: [
                    "mode": "primary",
                    "permissions": [
                        rule("*", "*", "deny"), rule("read", "*", "allow"), rule("glob", "*", "allow"),
                        rule("grep", "*", "allow"), rule("list", "*", "allow"), rule("read", "*.env", "deny"),
                        rule("read", "*.env.*", "deny"), rule("external_directory", "*", "deny"),
                    ],
                ],
                // opencode's defaults: edits and the shell allowed; with
                // subagentsOff, no subagent (FR-221).
                buildAgent: subagentsOff
                    ? ["mode": "primary", "permissions": [rule("subagent", "*", "deny")]] as [String: Any]
                    : ["mode": "primary"] as [String: Any],
            ],
            "share": "disabled",
            "update": "disable",
            "snapshots": false,
            "lsp": false,
            "automations": false,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: configuration, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Version

    func refusal(toolVersion version: String?) -> String? {
        guard let version, let major = Self.majorVersion(of: version) else {
            return "opencode reported no version this runner can read; it drives opencode "
                + "\(Self.minimumMajorVersion) or later"
        }
        guard major >= Self.minimumMajorVersion else {
            return "opencode \(major).x is installed; this runner drives opencode \(Self.minimumMajorVersion) "
                + "or later, whose flags and settings differ"
        }
        return nil
    }

    /// The first `<major>.<minor>` in `text` (`2.4.3`, `opencode 2.4.3`,
    /// `v2.4.3`): the major number, or nil when there is none. The exact
    /// form `--version` prints is not known (spike, section 8).
    static func majorVersion(of text: String) -> Int? {
        guard let expression = try? NSRegularExpression(pattern: #"(?<![0-9.])([0-9]{1,6})\.[0-9]+"#),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return Int(text[range])
    }

    // MARK: Output

    func watch(line: Data) -> OutputLine {
        guard let event = HarnessTranslations.object(line) else { return .nothing }
        switch event["type"] as? String {
        case "step_finish":
            let part = event["part"] as? [String: Any]
            return .usage(Self.usage(part?["tokens"]))
        case "retry":
            let error = event["error"] as? [String: Any]
            guard let status = Self.status(error?["status"]), Self.stoppingRetryStatuses.contains(status) else {
                return .nothing
            }
            return .stopNow
        default:
            return .nothing
        }
    }

    /// A `retry` line with one of these is not waited out (ADR 0024 item 11).
    static let stoppingRetryStatuses: Set<Int> = [402, 429]

    func read(standardOutput: Data, outputFile: Data?) throws -> ToolAnswer {
        var usage = RunUsage.none
        var stepTexts: [String] = []
        var answer: [String]?
        for line in standardOutput.split(separator: UInt8(ascii: "\n")) {
            guard let event = HarnessTranslations.object(Data(line)) else { continue }
            switch event["type"] as? String {
            case "error":
                throw ToolFailure.reportedError
            case "step_start":
                stepTexts = []
            case "text":
                if let text = (event["part"] as? [String: Any])?["text"] as? String { stepTexts.append(text) }
            case "step_finish":
                let part = event["part"] as? [String: Any]
                usage = usage.adding(Self.usage(part?["tokens"]))
                if part?["reason"] as? String == "stop" { answer = stepTexts }
                stepTexts = []
            default:
                continue
            }
        }
        guard let answer else { throw ToolFailure.unreadableOutput }
        return ToolAnswer(text: answer.joined(separator: "\n"), usage: usage)
    }

    /// The transcript of a run (FR-200), from its JSON lines (spike,
    /// section 2): every line's `sessionID` is the thread id, a `text`
    /// part is the agent's text, and a `tool_use` part is a tool call with
    /// its input and, by its state, its output or its error. An `error`
    /// line is a note naming its type, status and message; the provider's
    /// raw reply body in it is not kept.
    func transcript(standardOutput: Data, outputFile: Data?) -> HarnessTranscript {
        var transcript = HarnessTranscript()
        var read = false
        let text = HarnessTranslations.text
        for line in standardOutput.split(separator: UInt8(ascii: "\n")) {
            guard let event = HarnessTranslations.object(Data(line)) else { continue }
            read = true
            transcript.threadID = transcript.threadID ?? HarnessTranslations.string(event["sessionID"])
            let part = event["part"] as? [String: Any]
            switch event["type"] as? String {
            case "text":
                if let value = HarnessTranslations.string(part?["text"]) {
                    transcript.entries.append(.init(.agent, value))
                }
            case "tool_use":
                let state = part?["state"] as? [String: Any]
                let input = text(state?["input"]).map { ": \($0)" } ?? ""
                transcript.entries.append(.init(.toolCall, "Tool \(text(part?["tool"]) ?? "(unnamed)")\(input)"))
                if let output = text(state?["output"]) ?? text(state?["error"]) {
                    transcript.entries.append(.init(.toolResult, output))
                }
            case "error":
                let error = event["error"] as? [String: Any]
                let parts = [text(error?["type"]), Self.status(error?["status"]).map { "status \($0)" },
                             text(error?["message"])].compactMap { $0 }
                transcript.entries.append(.init(
                    .note, "The tool reported an error" + (parts.isEmpty ? "." : ": " + parts.joined(separator: ", "))))
            default:
                continue
            }
        }
        return read ? transcript : .unreadable
    }

    /// `TokenUsage.Info` (token-usage.ts L6-L18): input, output, reasoning
    /// and cache read and write. Reasoning is output; opencode's `cost` is
    /// not read.
    static func usage(_ tokens: Any?) -> RunUsage {
        let tokens = tokens as? [String: Any]
        let cache = tokens?["cache"] as? [String: Any]
        let count = HarnessTranslations.count
        return RunUsage(
            inputTokens: count(tokens?["input"]),
            outputTokens: HarnessTranslations.sum(count(tokens?["output"]), count(tokens?["reasoning"])),
            cacheReadTokens: count(cache?["read"]), cacheWriteTokens: count(cache?["write"]))
    }

    // MARK: Limit and sign-out

    /// No reply has been recorded from a real opencode run.
    var testedToolVersions: [String] { [] }

    /// One rule per `http_outcomes` rule of the provider, each naming its
    /// reply file under `replies/opencode/<provider>/`, and the provider's
    /// bare 403, which no rule names and which is a failure.
    var rules: [DetectorRule] {
        guard let provider else { return [] }
        let named = HTTPOutcomes.rules(for: provider).map { rule in
            DetectorRule(
                name: "an error line with status \(rule.status)"
                    + (rule.errorCodes.isEmpty ? "" : " and error code \(rule.errorCodes.joined(separator: " or "))")
                    + " is \(Self.describe(rule.outcome)), by the provider's http_outcomes",
                replyFile: (rule.replyFile as NSString).lastPathComponent, basis: rule.basis)
        }
        return named + [
            DetectorRule(
                name: "an error line with a bare 403, which no rule names, is a failure",
                replyFile: "run-forbidden.json", basis: .invented),
        ]
    }

    private static func describe(_ outcome: HTTPOutcomeRule.Outcome) -> String {
        switch outcome {
        case .limit(let window): "a \(window.rawValue) limit"
        case .rateLimited: "a short rate limit"
        case .signedOut: "a sign-out"
        }
    }

    func outcome(of evidence: RunEvidence, at now: Date) -> RunOutcome {
        guard let provider, case .process(let run) = evidence,
              let reply = Self.failedRequest(in: run, provider: provider)
        else { return .failed }
        return HTTPOutcomes.outcome(of: reply, for: provider)
    }

    /// The failed request a run reports: the `error` line of a run that
    /// exited by itself, not with 0, or the first stopping `retry` line of
    /// a run the driver stopped for it. Any other run reports none.
    static func failedRequest(in run: ToolRunRecord, provider: Provider) -> HTTPReplyRecord? {
        let events = run.standardOutput.split(separator: UInt8(ascii: "\n"))
            .compactMap { HarnessTranslations.object(Data($0)) }
        if run.endedByItself, !run.exitedZero,
           let line = events.first(where: { $0["type"] as? String == "error" }) {
            return record(of: line["error"], provider: provider)
        }
        if run.endedBy == .stop, let line = events.first(where: {
            $0["type"] as? String == "retry"
                && status(($0["error"] as? [String: Any])?["status"]).map(stoppingRetryStatuses.contains) == true
        }) {
            return record(of: line["error"], provider: provider)
        }
        return nil
    }

    /// The bounded record of opencode's `SessionError` object (spike,
    /// section 3): `status`, `retryAfterMs` as a `retry-after` in whole
    /// seconds, and `error.code` and `error.type` read from
    /// `response.body`, the provider's raw body, of which nothing else is
    /// kept. Nil without a status.
    static func record(of error: Any?, provider: Provider) -> HTTPReplyRecord? {
        guard let error = error as? [String: Any], let status = status(error["status"]) else { return nil }
        var headers: [String: String] = [:]
        let waitMilliseconds = HarnessTranslations.count(error["retryAfterMs"])
        if waitMilliseconds > 0 { headers[retryAfter] = String((waitMilliseconds + 999) / 1000) }
        let body = ((error["response"] as? [String: Any])?["body"] as? String).map { Data($0.utf8) } ?? Data()
        let fields = (try? JSONDecoder().decode(JSONValue.self, from: body))?["error"]
        return HTTPReplyRecord(
            status: status, headers: headers,
            allowedHeaders: (provider.descriptor.api?.responseHeaders.value ?? []) + [retryAfter],
            errorCode: field(fields?["code"]), errorType: field(fields?["type"]))
    }

    /// The header the wait opencode read from the reply is kept as.
    static let retryAfter = "retry-after"

    /// A status: a whole number from 100 to 599.
    static func status(_ value: Any?) -> Int? {
        let number = HarnessTranslations.count(value)
        return (100...599).contains(number) ? number : nil
    }

    /// A string, or a whole number as its decimal text, as
    /// `HTTPReplyRecord` reads the provider's own reply.
    private static func field(_ value: JSONValue?) -> String? {
        if let text = value?.stringValue { return text }
        return value?.intValue.map(String.init)
    }
}
