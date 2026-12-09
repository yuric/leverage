import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit
@testable import LeverageRunner

/// The harness translations' detection against every reply file under
/// `mac/Tests/StandIns/replies/` (plan HD-7, HD-8, PRD FR-068): each run
/// file's `meta.expect` is the outcome the translation of the harness that
/// runs its provider must give, or, for a status command's reply, the
/// answer `SignInStatus` must read from it. The tests run over every
/// harness and every login it accepts. The same files are what the
/// stand-ins play (HD-11), which the last tests here run.
@Suite("Harness translations against the reply files", .timeLimit(.minutes(Patience.minutes(2))))
struct DetectorFixtureTests {
    /// The reset time every limit reply that states one is filled in with,
    /// and the moment the run ended, an hour before it.
    static let resetAt = Date(timeIntervalSince1970: 1_795_000_000)
    static let endedAt = resetAt.addingTimeInterval(-3600)

    /// One harness and one login it accepts.
    struct Accepted: Sendable, CustomTestStringConvertible {
        let harness: LeverageKit.Harness
        let provider: Provider
        var testDescription: String { "\(harness.rawValue) on \(provider.rawValue)" }
    }

    /// Every harness with every login it accepts, and every token provider
    /// with the harness its wire families meet (ADR 0022, ADR 0024 item 5).
    static let accepted: [Accepted] = LeverageKit.Harness.allCases.flatMap { harness in
        harness.descriptor.acceptedLogins.map { Accepted(harness: harness, provider: $0) }
    } + Provider.allCases.filter { $0.kind == .apiToken }.compactMap { provider in
        ProviderTables.generated.harness(for: provider).map { Accepted(harness: $0.harness, provider: provider) }
    }

    /// The translation of the harness that runs `provider`'s credential.
    static func translation(for provider: Provider) throws -> any HarnessTranslation {
        let harness = try #require(ProviderTables.generated.harness(for: provider)?.harness, "\(provider)")
        return HarnessTranslations.translation(for: harness, provider: provider)
    }

    @Test("every harness is a command-line tool with a translation, and every provider runs on one")
    func everyLoginHasATranslation() {
        for harness in LeverageKit.Harness.allCases {
            #expect(harness.descriptor.runtime == .cliTool, "\(harness)")
        }
        #expect(Set(Self.accepted.map(\.provider)) == Set(Provider.allCases))
        #expect(HarnessTranslations.translation(for: .claudeCode) is ClaudeCodeTranslation)
        #expect(HarnessTranslations.translation(for: .codex) is CodexTranslation)
        #expect(HarnessTranslations.translation(for: .agy) is AgyTranslation)
        #expect(HarnessTranslations.translation(for: .grok) is GrokTranslation)
        #expect(HarnessTranslations.translation(for: .opencode) is OpenCodeTranslation)
    }

    @Test("every reply file gives the outcome its meta expects", arguments: RecordedReply.paths)
    func replyFile(path: String) throws {
        let reply = try RecordedReply(path: path)
        let record = reply.record(resetAt: Self.resetAt)
        switch reply.meta.kind {
        case "run":
            let outcome = try Self.translation(for: reply.provider).outcome(of: .process(record), at: Self.endedAt)
            #expect(outcome == (try reply.expectedOutcome(resetAt: Self.resetAt)), "\(path)")
        case "status":
            let entry = try #require(ProviderCatalog.entry(for: reply.provider.rawValue))
            let result = SubprocessResult(
                termination: record.termination, standardOutput: record.standardOutput,
                standardError: record.standardError, endedBy: nil, outputTruncated: false)
            let answer = SignInStatus.answer(entry.status.value.reading, result)
            #expect(reply.meta.expect == "signed_out", "\(path): a status reply is recorded signed out")
            #expect(answer == (reply.meta.expect == "signed_in" ? .signedIn : .signedOut), "\(path)")
        default:
            Issue.record("\(path): unknown kind \(reply.meta.kind)")
        }
    }

    @Test("each login has a limit, a short rate limit, a sign-out and a failure; a token, its rules and a failure",
          arguments: accepted)
    func coverage(_ accepted: Accepted) throws {
        let provider = accepted.provider
        let runs = try RecordedReply.all().filter { $0.provider == provider && $0.meta.kind == "run" }
        let expected = Set(runs.map(\.meta.expect))
        guard provider.kind == .apiToken else {
            #expect(expected == ["limit", "rate_limited", "signed_out", "failed"], "\(accepted.testDescription)")
            return
        }
        // A token's limit is a provider's rule with a window, which not every
        // provider documents (grok_api has none).
        var ruled: Set<String> = ["failed"]
        for rule in HTTPOutcomes.rules(for: provider) {
            switch rule.outcome {
            case .limit: ruled.insert("limit")
            case .rateLimited: ruled.insert("rate_limited")
            case .signedOut: ruled.insert("signed_out")
            }
        }
        #expect(expected == ruled, "\(accepted.testDescription)")
        #expect(expected.isSuperset(of: ["rate_limited", "signed_out", "failed"]), "\(accepted.testDescription)")
    }

    @Test("a translation's rules name every run reply of each login it accepts, with the file's basis",
          arguments: accepted)
    func rulesNameTheirFiles(_ accepted: Accepted) throws {
        let provider = accepted.provider
        let detector = HarnessTranslations.translation(for: accepted.harness, provider: provider)
        let runs = try RecordedReply.all().filter { $0.provider == provider && $0.meta.kind == "run" }
        let byName = Dictionary(uniqueKeysWithValues: runs.map { ($0.fileName, $0) })
        #expect(Set(detector.rules.map(\.replyFile)) == Set(byName.keys), "\(provider)")
        #expect(detector.rules.count == byName.count, "\(provider): one rule per reply file")
        for rule in detector.rules {
            let file = try #require(byName[rule.replyFile], "\(provider): \(rule.replyFile)")
            #expect(rule.basis.rawValue == file.meta.basis, "\(provider): \(rule.replyFile)")
            #expect(!rule.name.isEmpty)
        }
    }

    @Test("a translation was tested against the tool versions of its recorded replies", arguments: accepted)
    func testedVersions(_ accepted: Accepted) throws {
        let provider = accepted.provider
        let detector = HarnessTranslations.translation(for: accepted.harness, provider: accepted.provider)
        let recorded = try RecordedReply.all().filter {
            $0.provider == provider && $0.meta.kind == "run" && $0.meta.basis == "recorded_no_login"
        }
        #expect(detector.testedToolVersions == Array(Set(recorded.map(\.meta.toolVersion))).sorted(), "\(provider)")
    }

    @Test("a reply that does not end the account is never read as stopping it")
    func onlyLimitsAndSignOutsStop() throws {
        for reply in try RecordedReply.all() where reply.meta.kind == "run" {
            let detector = try Self.translation(for: reply.provider)
            let outcome = detector.outcome(of: .process(reply.record(resetAt: Self.resetAt)), at: Self.endedAt)
            #expect(outcome.stopsTheAccount == ["limit", "signed_out"].contains(reply.meta.expect), "\(reply.path)")
        }
    }

    @Test("an empty run, and a run that exited 0 with an empty answer, are plain failures", arguments: accepted)
    func emptyRuns(_ accepted: Accepted) throws {
        let provider = accepted.provider
        let detector = HarnessTranslations.translation(for: accepted.harness, provider: accepted.provider)
        for status: Int32 in [0, 1, 2] {
            let record = ToolRunRecord(termination: .exited(status), standardOutput: Data(), standardError: Data())
            #expect(detector.outcome(of: .process(record), at: Self.endedAt) == .failed, "\(provider) \(status)")
        }
        let killed = ToolRunRecord(
            termination: .signaled(15), standardOutput: Data(), standardError: Data(), endedBy: .timeLimit)
        #expect(detector.outcome(of: .process(killed), at: Self.endedAt) == .failed, "\(provider)")
    }

    @Test("a command-line harness reads only its tool's record: a provider reply's record is a failure to it",
          arguments: accepted)
    func httpEvidenceIsNotRead(_ accepted: Accepted) {
        let detector = HarnessTranslations.translation(for: accepted.harness, provider: accepted.provider)
        for status in [401, 402, 403, 429, 500] {
            let reply = HTTPReplyRecord(
                status: status, headers: [:], allowedHeaders: [], errorCode: "insufficient_quota",
                errorType: "rate_limit_error")
            #expect(detector.outcome(of: .http(reply), at: Self.endedAt) == .failed, "\(accepted.provider) \(status)")
        }
    }

    // MARK: Guards no reply file reaches

    struct Inline: Sendable, CustomTestStringConvertible {
        let provider: Provider
        let why: String
        let exit: Int32
        let stdout: String
        let stderr: String
        var endedBy: SubprocessEnd? = nil
        var testDescription: String { "\(provider.rawValue): \(why)" }
    }

    static let inline: [Inline] = [
        Inline(
            provider: .claude, why: "an error that names a window but no limit",
            exit: 1, stdout: #"{"type":"result","is_error":true,"result":"API Error: 500 while saving the weekly report"}"#,
            stderr: ""),
        Inline(
            provider: .claude, why: "a result that is no error, with a 429 on standard error",
            exit: 0, stdout: #"{"type":"result","is_error":false,"result":"done"}"#,
            stderr: "retrying after 429 Too Many Requests"),
        Inline(
            provider: .claude, why: "a limit reply cut off by Leverage's time limit",
            exit: 1, stdout: #"{"type":"result","is_error":true,"result":"You have reached your weekly limit."}"#,
            stderr: "", endedBy: .timeLimit),
        Inline(
            provider: .codex, why: "reconnect errors in a run that then succeeded",
            exit: 0,
            stdout: #"{"type":"error","message":"Reconnecting... 1/5 (unexpected status 429 Too Many Requests)"}"#
                + "\n" + #"{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}"#,
            stderr: ""),
        Inline(
            provider: .gemini, why: "a successful reply with a 429 on standard error",
            exit: 0, stdout: #"{"status":"SUCCESS","response":"done","error":"429 Too Many Requests"}"#,
            stderr: "429 Too Many Requests"),
        Inline(
            provider: .grok, why: "a sign-out reply cut off by a stop",
            exit: 1, stdout: "You are not authenticated.\n", stderr: "", endedBy: .stop),
        // Review: Grok's standard output is the agent's answer; text in it
        // never reads as a limit or a sign-out, whatever the exit status.
        Inline(
            provider: .grok, why: "an answer that says it is not authenticated and names a limit, on standard output",
            exit: 1,
            stdout: "You are not authenticated. Your weekly limit was reached; it resets at 2027-01-01T00:00:00Z.\n",
            stderr: ""),
        Inline(
            provider: .codex, why: "an output limit, which is no usage limit",
            exit: 1,
            stdout: #"{"type":"turn.failed","error":{"message":"the output limit of the model was reached"}}"#,
            stderr: ""),
    ]

    @Test("a reply a guard keeps from being read is a plain failure", arguments: inline)
    func guards(_ case_: Inline) throws {
        let detector = try Self.translation(for: case_.provider)
        let record = ToolRunRecord(
            termination: .exited(case_.exit), standardOutput: Data(case_.stdout.utf8),
            standardError: Data(case_.stderr.utf8), endedBy: case_.endedBy)
        #expect(detector.outcome(of: .process(record), at: Self.endedAt) == .failed)
    }

    // Review: a run killed by a signal Leverage did not send (a crash, an
    // outside kill) ended before it finished its reply: never read.
    @Test("a run killed by a signal is never read, whatever it printed", arguments: try RecordedReply.all().filter {
        $0.meta.kind == "run" && ["limit", "signed_out"].contains($0.meta.expect)
    }.map(\.path))
    func signaled(path: String) throws {
        let reply = try RecordedReply(path: path)
        let record = reply.record(resetAt: Self.resetAt)
        let detector = try Self.translation(for: reply.provider)
        for signal: Int32 in [9, 15] {
            let killed = ToolRunRecord(
                termination: .signaled(signal), standardOutput: record.standardOutput,
                standardError: record.standardError)
            #expect(detector.outcome(of: .process(killed), at: Self.endedAt) == .failed, "\(path) \(signal)")
        }
    }

    // Review: a stated time is a reset time only after a reset word, never a
    // log line's own leading timestamp.
    @Test("a time is a reset time only after resets, reset at or try again at, on the same line")
    func resetWords() {
        let base = Date(timeIntervalSince1970: 1_795_000_000)
        #expect(ReplyReading.statedTime(in: "2026-11-20T01:23:00Z ERROR you hit your weekly limit") == nil)
        #expect(ReplyReading.statedTime(
            in: "2026-11-20T01:23:00Z ERROR weekly limit; it resets at 2026-11-18T11:06:40Z") == base)
        #expect(ReplyReading.statedTime(in: "Limit reached. Try again at 2026-11-18T11:06:40Z.") == base)
        #expect(ReplyReading.statedTime(in: "reset at: 2026-11-18T11:06:40Z") == base)
        #expect(ReplyReading.statedTime(in: "it resets soon\n2026-11-20T01:23:00Z next line") == nil)
        // Second review: a bare "reset" or a "try again" with no "at" is no
        // reset word.
        #expect(ReplyReading.statedTime(in: "weekly limit; password reset 2026-11-18T11:06:40Z") == nil)
        #expect(ReplyReading.statedTime(in: "weekly limit, try again later (logged 2026-11-18T11:06:40Z)") == nil)
        #expect(ReplyReading.outcome(
            errorText: "2026-11-20T01:23:00Z weekly limit reached", signedOutPhrases: [])
            == .limit(window: .weekly, resetAt: nil))
    }

    @Test("a time the reply states in another form is read; one it does not state is not estimated")
    func statedTimes() {
        let base = Date(timeIntervalSince1970: 1_795_000_000)
        #expect(ReplyReading.statedTime(in: "resets at 2026-11-18T11:06:40Z.") == base)
        #expect(ReplyReading.statedTime(in: "resets at 2026-11-18T11:06:40.000Z") == base)
        #expect(ReplyReading.statedTime(in: "resets at 2026-11-18T12:06:40+01:00") == base)
        #expect(ReplyReading.statedTime(in: "resets in 2 hours") == nil)
        #expect(ReplyReading.time(fromSeconds: 1_795_000_000) == base)
        #expect(ReplyReading.time(fromSeconds: "1795000000") == base)
        #expect(ReplyReading.time(fromSeconds: "soon") == nil)
    }

    // A tool's output is untrusted: a number that is no time the contract's
    // four-digit years can state is no reset time, and nothing is estimated.
    @Test("a reset time that is no finite time inside years 1 to 9999 is not read", arguments: [
        "1e30", "-1e30", "1795000000000", "253402300800", "-62135596801", #""nan""#, #""inf""#, #""-inf""#,
        #""infinity""#, #""1e30""#,
    ])
    func unstatedSeconds(text: String) throws {
        let object = try #require(try JSONSerialization.jsonObject(with: Data("{\"at\":\(text)}".utf8)) as? [String: Any])
        #expect(ReplyReading.time(fromSeconds: object["at"]) == nil)
    }

    @Test("the first and the last second of years 1 to 9999 are read")
    func edgeSeconds() {
        #expect(ReplyReading.time(fromSeconds: -62_135_596_800) == Date(timeIntervalSince1970: -62_135_596_800))
        #expect(ReplyReading.time(fromSeconds: 253_402_300_799) == Date(timeIntervalSince1970: 253_402_300_799))
    }

    @Test("a Codex limit whose reset time is out of range is a limit with no reset time",
          arguments: ["1e30", #""nan""#, "1795000000000"])
    func codexLimitWithNoBelievableReset(resetsAt: String) throws {
        let stdout = #"{"type":"error","message":"You've hit your usage limit.","limit":"#
            + #"{"window":"five_hour","resets_at":\#(resetsAt)}}"# + "\n"
            + #"{"type":"turn.failed","error":{"message":"You've hit your usage limit."}}"#
        let record = ToolRunRecord(
            termination: .exited(1), standardOutput: Data(stdout.utf8), standardError: Data(), endedBy: nil)
        let detector = try Self.translation(for: .codex)
        #expect(detector.outcome(of: .process(record), at: Self.endedAt) == .limit(window: .fiveHour, resetAt: nil))
    }

    @Test("Antigravity reporting authentication required on standard error alongside a generic JSON error is a sign-out")
    func agyAuthenticationRequiredOnStderrIsSignedOut() throws {
        let stdout = #"{"conversation_id":"","status":"ERROR","response":"","error":"authentication failed or timed out","num_turns":0}"#
        let stderr = "Error: authentication required. Run 'agy' to log in, then retry.\nerror: authentication failed or timed out\n"
        let record = ToolRunRecord(
            termination: .exited(1), standardOutput: Data(stdout.utf8), standardError: Data(stderr.utf8), endedBy: nil)
        let detector = try Self.translation(for: .gemini)
        #expect(detector.outcome(of: .process(record), at: Self.endedAt) == .signedOut)
    }

    @Test("Antigravity personal-plan restriction or missing access stays a failure, never signedOut")
    func agyPersonalPlanOrNoAccessStaysFailure() throws {
        let detector = try Self.translation(for: .gemini)
        for message in [
            "Personal plans are not allowed for this Google Account.",
            "Personal plans are disabled by administrator policy.",
            "Consumer account sign-in is disabled by administrator policy.",
            "Personal plans are not available for enterprise SSO sign-in.",
            "An enterprise license is required by administrator policy.",
            "Stored plan is not permitted by administrator policy.",
            "This Google Account doesn't have access to Antigravity",
        ] {
            let stdout = #"{"conversation_id":"","status":"ERROR","response":"","error":"\#(message)","num_turns":0}"#
            let record = ToolRunRecord(
                termination: .exited(1), standardOutput: Data(stdout.utf8), standardError: Data(), endedBy: nil)
            #expect(detector.outcome(of: .process(record), at: Self.endedAt) == .failed)
        }
    }

    // MARK: The stand-ins play the same files

    /// One tool's work prompt as its translation runs it, closely enough for the
    /// stand-in: the prompt and the flags the stand-in reads.
    static func workPrompt(_ tool: String, folder: URL) -> [String] {
        let prompt = "Work on criterion 1. End with LEVERAGE-EVIDENCE: <where> or LEVERAGE-CANNOT: <why>."
        switch tool {
        case "claude": return ["-p", prompt, "--output-format", "json"]
        case "codex": return ["exec", prompt, "--json", "-C", folder.path]
        case "agy": return ["-p", prompt, "--output-format", "json"]
        default: return ["-p", prompt, "--cwd", folder.path]
        }
    }

    struct Played: Sendable, CustomTestStringConvertible {
        let provider: Provider
        let reply: String
        let expect: RunOutcome
        var testDescription: String { "\(provider.rawValue) plays \(reply)" }
    }

    static let played: [Played] = [
        Played(provider: .claude, reply: "claude/run-limit-five-hour.json", expect: .limit(window: .fiveHour, resetAt: nil)),
        Played(provider: .codex, reply: "codex/run-limit-five-hour.json", expect: .limit(window: .fiveHour, resetAt: nil)),
        Played(provider: .gemini, reply: "gemini/run-limit-per-model.json", expect: .limit(window: .perModel, resetAt: nil)),
        Played(provider: .grok, reply: "grok/run-limit-spend.json", expect: .limit(window: .spend, resetAt: nil)),
        Played(provider: .codex, reply: "codex/run-rate-limited.json", expect: .rateLimited),
    ]

    @Test("a reply a stand-in plays by a directive is what the translation reads, with the reset it was given",
          arguments: played)
    func standInPlays(_ case_: Played) async throws {
        let folder = try TemporaryFolder(prefix: "detector-standin")
        let tools = try StandIns.copy(into: folder.url)
        let entry = try #require(ProviderCatalog.entry(for: case_.provider.rawValue))
        let account = entry.accountFolderVariable.value == nil ? nil : try folder.folder("account")
        try tools.signIn(entry.toolName, accountFolder: account)
        let resetIn = 300
        try tools.write(scenario: StandInScenario(directives: [
            .reply(case_.reply, tool: entry.toolName, account: account, onPrompt: 1, resetInSeconds: resetIn)
        ]))
        let work = try folder.folder("work")
        let environment = ProviderCatalog.toolEnvironment(
            for: entry, from: ProcessInfo.processInfo.environment, toolFolder: tools.bin.path,
            accountFolder: account?.path, supportFolder: folder.path("support").path, toolDir: tools.bin.path)

        let started = Date()
        let result = try await Subprocess.run(SubprocessRequest(
            executable: tools.tool(entry.toolName).path, arguments: Self.workPrompt(entry.toolName, folder: work),
            environment: environment, workingDirectory: work.path, timeLimit: Patience.scaled(.seconds(30)),
            gracePeriod: .seconds(2)))
        let ended = Date()
        let detector = try Self.translation(for: case_.provider)
        let outcome = detector.outcome(of: .process(ToolRunRecord(result)), at: ended)

        switch (outcome, case_.expect) {
        case (.limit(let window, let resetAt), .limit(let expectedWindow, _)):
            #expect(window == expectedWindow)
            // The stand-in states the reset to the second.
            let reset = try #require(resetAt, "the reset time the stand-in filled in")
            #expect(reset >= started.addingTimeInterval(Double(resetIn) - 1))
            #expect(reset <= ended.addingTimeInterval(Double(resetIn) + 1))
        default:
            #expect(outcome == case_.expect)
        }

        // The next work prompt is answered: the reply was given once.
        let again = try await Subprocess.run(SubprocessRequest(
            executable: tools.tool(entry.toolName).path, arguments: Self.workPrompt(entry.toolName, folder: work),
            environment: environment, workingDirectory: work.path, timeLimit: Patience.scaled(.seconds(30)),
            gracePeriod: .seconds(2)))
        #expect(again.succeeded)
    }

    @Test("a sign-out directive gives the recorded signed-out reply, which the translation reads as a sign-out",
          arguments: ["claude", "codex"])
    func standInSignsOut(tool: String) async throws {
        let folder = try TemporaryFolder(prefix: "detector-standin")
        let tools = try StandIns.copy(into: folder.url)
        let entry = try #require(ProviderCatalog.entry(for: tool))
        let account = try folder.folder("account")
        try tools.signIn(tool, accountFolder: account)
        try tools.write(scenario: StandInScenario(directives: [.signOut(tool: tool, account: account, beforePrompt: 1)]))
        let work = try folder.folder("work")
        let environment = ProviderCatalog.toolEnvironment(
            for: entry, from: ProcessInfo.processInfo.environment, toolFolder: tools.bin.path,
            accountFolder: account.path, supportFolder: folder.path("support").path, toolDir: tools.bin.path)
        let result = try await Subprocess.run(SubprocessRequest(
            executable: tools.tool(tool).path, arguments: Self.workPrompt(tool, folder: work),
            environment: environment, workingDirectory: work.path, timeLimit: Patience.scaled(.seconds(30)),
            gracePeriod: .seconds(2)))
        let provider = try #require(Provider(rawValue: tool))
        let detector = try Self.translation(for: provider)
        #expect(detector.outcome(of: .process(ToolRunRecord(result)), at: Date()) == .signedOut)
        #expect(!tools.isSignedIn(tool, accountFolder: account))
    }
}

/// One reply file, read as the detection tests need it. (`ReplyFile`, in
/// InterruptionTests.swift, is the shorter form the flow tests use.)
struct RecordedReply: Sendable {
    struct Meta: Decodable, Sendable {
        let provider: String
        let toolVersion: String
        let basis: String
        let kind: String
        let expect: String
        let expectWindow: String?
        let expectReset: String?
    }

    struct Contents: Decodable {
        let meta: Meta
        let exitStatus: Int32
        let stdout: String
        let stderr: String
    }

    /// Relative to the replies folder, such as `claude/run-signed-out.json`.
    let path: String
    let provider: Provider
    let meta: Meta
    let exitStatus: Int32
    let stdout: String
    let stderr: String

    var fileName: String { (path as NSString).lastPathComponent }

    /// Every run and status reply's path, sorted: a login's under
    /// `<provider>/`, and a token's run replies under `<harness>/<provider>/`,
    /// which show its provider's HTTP outcome rules as the harness's
    /// translation reads them. Usage replies have their own shape and are
    /// exercised by the helper's reader fixture tests.
    static let paths: [String] = {
        let root = StandIns.replies
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix("usage-") } ?? []
        return files.map { String($0.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1)) }
            .filter { path in providerFolder(of: path) != nil }
            .sorted()
    }()

    /// The provider a reply's folder names: `<provider>/` for a login, or
    /// `<harness>/<provider>/` for a token run on that harness; nil for any
    /// other folder.
    static func providerFolder(of path: String) -> Provider? {
        let parts = path.split(separator: "/").map(String.init)
        if parts.count == 2 { return Provider(rawValue: parts[0]) }
        guard parts.count == 3, let harness = LeverageKit.Harness(rawValue: parts[0]),
              let provider = Provider(rawValue: parts[1]),
              ProviderTables.generated.harness(for: provider)?.harness == harness
        else { return nil }
        return provider
    }

    static func all() throws -> [RecordedReply] {
        let files = try paths.map(RecordedReply.init(path:))
        if files.isEmpty { throw RecordedReplyError("no reply file under \(StandIns.replies.path)") }
        return files
    }

    init(path: String) throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let contents = try decoder.decode(
            Contents.self, from: Data(contentsOf: StandIns.replies.appendingPathComponent(path)))
        guard let provider = Provider(rawValue: contents.meta.provider),
            Self.providerFolder(of: path) == provider
        else { throw RecordedReplyError("\(path): provider \(contents.meta.provider) is not its folder") }
        self.path = path
        self.provider = provider
        meta = contents.meta
        exitStatus = contents.exitStatus
        stdout = contents.stdout
        stderr = contents.stderr
    }

    /// The run as a translation is given it, with the reset time filled in as
    /// the stand-in fills it in.
    func record(resetAt: Date) -> ToolRunRecord {
        func filled(_ text: String) -> Data {
            let iso = ISO8601DateFormatter().string(from: resetAt)
            return Data(text
                .replacingOccurrences(of: "@RESET_AT_ISO@", with: iso)
                .replacingOccurrences(of: "\"@RESET_AT_EPOCH@\"", with: String(Int(resetAt.timeIntervalSince1970)))
                .utf8)
        }
        return ToolRunRecord(termination: .exited(exitStatus), standardOutput: filled(stdout), standardError: filled(stderr))
    }

    func expectedOutcome(resetAt: Date) throws -> RunOutcome {
        switch meta.expect {
        case "limit":
            guard let name = meta.expectWindow, let window = LimitWindow(rawValue: name) else {
                throw RecordedReplyError("\(path): a limit names no window")
            }
            switch meta.expectReset {
            case "stated": return .limit(window: window, resetAt: resetAt)
            case "none": return .limit(window: window, resetAt: nil)
            default: throw RecordedReplyError("\(path): expect_reset must be stated or none")
            }
        case "rate_limited": return .rateLimited
        case "signed_out": return .signedOut
        case "failed": return .failed
        default: throw RecordedReplyError("\(path): unknown expectation \(meta.expect)")
        }
    }
}

struct RecordedReplyError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// The words that name a limit's window (plan HD-7), which every
/// translation's detection reads.
@Suite("Limit window words")
struct LimitWindowWordsTests {
    @Test("a structured field names a window by the contract's word, in any case")
    func windowNamed() {
        #expect(LimitWindowWords.window(named: "five_hour") == .fiveHour)
        #expect(LimitWindowWords.window(named: "WEEKLY") == .weekly)
        #expect(LimitWindowWords.window(named: "per-model") == .perModel)
        #expect(LimitWindowWords.window(named: " spend ") == .spend)
        #expect(LimitWindowWords.window(named: "daily") == nil)
        #expect(LimitWindowWords.window(named: "") == nil)
    }

    @Test("every window has its words, and the contract's own word is among them")
    func everyWindowHasWords() {
        for window in LimitWindow.allCases {
            #expect(LimitWindowWords.words(for: window).contains(window.rawValue), "\(window)")
        }
    }

    @Test("free text names a window only by a whole word", arguments: [
        ("You've reached your 5-hour limit.", [LimitWindow.fiveHour]),
        ("five hour usage limit reached", [.fiveHour]),
        ("Weekly limit reached; per-model limit also reached", [.weekly, .perModel]),
        ("per model limit, then the weekly one", [.perModel, .weekly]),
        ("monthly spend cap reached", [.spend]),
        ("Rate limited. Try again in 5 seconds.", []),
        ("You are spending fast", []),
        ("biweekly report", []),
        ("five_hourly", []),
        ("", []),
    ])
    func windowsInText(text: String, windows: [LimitWindow]) {
        #expect(LimitWindowWords.windows(in: text) == windows)
        #expect(LimitWindowWords.window(in: text) == windows.first)
    }
}
