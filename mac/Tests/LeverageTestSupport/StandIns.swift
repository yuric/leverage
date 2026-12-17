import Foundation
import LeverageKit

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The stand-in tools of `mac/Tests/StandIns/` (plan PV-7): the four
/// providers' tools, the stand-in runner, the stand-in installer and archive,
/// and the scripts `SubprocessTests` runs.
///
/// A test never runs the stand-ins where they are checked in: it copies the
/// folder into a temporary folder of its own with `copy(into:)` and points
/// `LEVERAGE_TOOL_DIR` at the copy's `bin`. The copy keeps its state beside
/// itself, in `state/`, so no two tests share it and nothing reaches it
/// through the environment. `provider_tool.py` documents every file.
public enum StandIns {
    /// The provider HTTP guard does not see this process as a test runner.
    public struct NotATestProcess: Error, CustomStringConvertible {
        public var description: String {
            "ProviderHTTPTestGuard does not see this process as a test runner (FR-074): "
                + "\(CommandLine.arguments.first ?? "")"
        }
    }

    /// `mac/Tests/StandIns/`, found from this file's own path (SwiftPM takes
    /// no resources from outside a target's folder).
    public static let sourceFolder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // LeverageTestSupport
        .deletingLastPathComponent()  // Tests
        .appendingPathComponent("StandIns", isDirectory: true)

    /// `mac/Tests/StandIns/replies/`: one folder per login provider, one
    /// reply file per reply a detector rule follows (plan HD-8). The detector
    /// tests read them here; the stand-ins play the copy's.
    public static let replies = sourceFolder.appendingPathComponent("replies", isDirectory: true)

    /// The providers' tools and opencode, the harness of API tokens, by
    /// the name of their program.
    public static let toolNames = ["claude", "codex", "agy", "grok", "opencode"]

    /// The made-up email and organisation the stand-ins' status output
    /// prints, which a secret scan must never find in a log or the database.
    public static let statusEmail = "standin.owner@example.invalid"
    public static let statusOrganisation = "Stand-in Example Org"

    /// Copies the stand-ins into `folder/StandIns` and returns the copy.
    ///
    /// `/bin/cp` writes the copy, in a process of its own, so no descriptor
    /// of a copied file is ever open in the test's process. A child another
    /// test made there while a file was open held a copy of that descriptor
    /// until its exec (close-on-exec or not, and for good without it, as
    /// `FileManager.copyItem` opens on Linux), and Linux then refused to run
    /// the copied tool (ETXTBSY: exit 126 through `/bin/sh`).
    ///
    /// It also refuses a process `ProviderHTTPTestGuard` does not see as a
    /// test runner (FR-074), so every test lane and toolchain that uses the
    /// stand-ins, the Linux end-to-end runs included, shows the guard is on.
    public static func copy(into folder: URL) throws -> StandInTools {
        guard ProviderHTTPTestGuard.inTestProcess else { throw NotATestProcess() }
        let root = folder.appendingPathComponent("StandIns", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let entries = try files.contentsOfDirectory(atPath: sourceFolder.path)
            .filter { !["state", "__pycache__"].contains($0) }
            .map { sourceFolder.appendingPathComponent($0).path }
        try runCopy(["-R"] + entries + [root.path])
        let tools = StandInTools(root: root)
        // Keep the programs runnable whatever the source's modes are.
        for program in toolNames.map(tools.tool) + [tools.docker] + StandInTools.scripts.map(tools.file) {
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        }
        return tools
    }

    /// Runs `/bin/cp` with `arguments` and waits for it.
    private static func runCopy(_ arguments: [String]) throws {
        let argv: [UnsafeMutablePointer<CChar>?] = (["/bin/cp"] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, "/bin/cp", nil, nil, argv, environ)
        guard spawned == 0 else { throw POSIXError(POSIXErrorCode(rawValue: spawned) ?? .EIO) }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ECHILD) }
        }
        // Exited (the low seven bits are 0) with code 0.
        guard status & 0x7f == 0, (status >> 8) & 0xff == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: ["status": Int(status)])
        }
    }
}

/// One copy of the stand-ins, in a test's own temporary folder.
public struct StandInTools: Sendable {
    static let scripts = [
        "stand_in_runner.sh", "installer.sh", "big_output.sh", "sleeping_grandchild.sh", "token_runner.sh",
        "runner_launch_check.sh",
    ]

    public let root: URL

    /// The folder `LEVERAGE_TOOL_DIR` points at.
    public var bin: URL { root.appendingPathComponent("bin", isDirectory: true) }
    public var state: URL { root.appendingPathComponent("state", isDirectory: true) }

    /// A provider's stand-in tool: `claude`, `codex`, `agy` or `grok`.
    public func tool(_ name: String) -> URL { bin.appendingPathComponent(name) }

    /// A file at the copy's top level, such as `big_output.sh`.
    public func file(_ name: String) -> URL { root.appendingPathComponent(name) }

    public var runner: URL { file("stand_in_runner.sh") }
    /// The stand-in `docker` (`docker_tool.py`), for Hosted apps' build and
    /// push (FR-175, FR-177).
    public var docker: URL { bin.appendingPathComponent("docker") }
    /// The token channel's stand-in runner, which records the sizes of its
    /// standard input and exits (`token_runner.sh`).
    public var tokenRunner: URL { file("token_runner.sh") }
    /// The end-to-end harness's runner, which starts the real runner only
    /// with the test's loopback provider address (`runner_launch_check.sh`).
    public var runnerLaunchCheck: URL { file("runner_launch_check.sh") }
    public var installer: URL { file("installer.sh") }
    public var archive: URL { file("standin-tool.tar.gz") }
    /// The copy's reply files, which the stand-ins play.
    public var replies: URL { root.appendingPathComponent("replies", isDirectory: true) }

    /// Writes the scenario the stand-ins follow (see `provider_tool.py`).
    public func write(scenario: StandInScenario) throws {
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        try encoder.encode(scenario).write(to: state.appendingPathComponent("scenario.json"))
    }

    /// The Python script to run with the provider API scenario and a port file.
    public var providerAPI: URL { file("provider_api.py") }

    /// Writes the scenario for the stand-in provider API and returns its URL.
    /// Its requests are logged alongside it, apart from the tool calls.
    @discardableResult
    public func writeProviderAPIScenario(tokens: [String: StandInScenario.TokenDirective]) throws -> URL {
        let folder = state.appendingPathComponent("provider-api", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("scenario.json")
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        try encoder.encode(["tokens": tokens]).write(to: url, options: .atomic)
        return url
    }

    /// Plays the owner signing in: for a tool with an account folder, that
    /// folder; for `agy` and `grok`, or with no folder, the Mac's one sign-in.
    public func signIn(_ tool: String, accountFolder: URL? = nil) throws {
        let mark = markFile(tool, accountFolder: accountFolder)
        try FileManager.default.createDirectory(
            at: mark.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("signed in\n".utf8).write(to: mark)
    }

    public func signOut(_ tool: String, accountFolder: URL? = nil) throws {
        let mark = markFile(tool, accountFolder: accountFolder)
        if FileManager.default.fileExists(atPath: mark.path) {
            try FileManager.default.removeItem(at: mark)
        }
    }

    public func isSignedIn(_ tool: String, accountFolder: URL? = nil) -> Bool {
        FileManager.default.fileExists(atPath: markFile(tool, accountFolder: accountFolder).path)
    }

    /// Lets a review that waits for its gate file answer.
    public func openGate(_ name: String) throws {
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data().write(to: state.appendingPathComponent(name))
    }

    /// Every run of a provider's stand-in tool so far, oldest first.
    public func calls() throws -> [StandInCall] {
        let log = state.appendingPathComponent("calls.jsonl")
        guard FileManager.default.fileExists(atPath: log.path) else { return [] }
        return try String(contentsOf: log, encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONDecoder().decode(StandInCall.self, from: Data($0.utf8)) }
    }

    /// What each start of the token channel's stand-in runner recorded.
    public func tokenRunnerStarts() throws -> [StandInTokenRunnerStart] {
        let folder = state.appendingPathComponent("token-runner", isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".json") }
            .map { name in
                try JSONDecoder().decode(
                    StandInTokenRunnerStart.self, from: Data(contentsOf: folder.appendingPathComponent(name)))
            }
            .sorted { $0.pid < $1.pid }
    }

    /// What each start of the stand-in runner recorded, by process id.
    public func runnerStarts() throws -> [StandInRunnerStart] {
        let folder = state.appendingPathComponent("runner", isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".json") }
            .map { name in
                try JSONDecoder().decode(
                    StandInRunnerStart.self,
                    from: Data(contentsOf: folder.appendingPathComponent(name)))
            }
            .sorted { $0.pid < $1.pid }
    }

    private func markFile(_ tool: String, accountFolder: URL?) -> URL {
        if let accountFolder,
           ProviderCatalog.entries.first(where: { $0.toolName == tool })?.accountFolderVariable.value != nil {
            return accountFolder.appendingPathComponent(".standin-signed-in")
        }
        return state.appendingPathComponent("signed-in-\(tool)")
    }
}

/// The script the stand-ins follow.
public struct StandInScenario: Encodable, Sendable {
    public struct Review: Encodable, Sendable {
        /// The criteria numbers this round fails.
        public var fail: [Int]
        public var notes: String?

        public init(fail: [Int] = [], notes: String? = nil) {
            self.fail = fail
            self.notes = notes
        }
    }

    public enum Builder: String, Encodable, Sendable {
        /// Writes the criterion's file and answers its evidence line.
        case evidence
        /// Answers `LEVERAGE-CANNOT:`.
        case cannot
        /// Writes the file and gives no marker line.
        case silent
    }

    /// What one account does at one of its work prompts (plan HD-11). A
    /// work prompt is a build or a review prompt; the answering check's
    /// "ready" prompt is not one. Every directive counts the account's work
    /// prompts and none reads a clock.
    public struct Directive: Encodable, Sendable {
        /// The tool's program: `claude`, `codex`, `agy` or `grok`.
        public var tool: String
        /// The account folder (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `HOME` for
        /// `agy`, `GROK_HOME`) the directive applies to; nil for a run with no
        /// isolated account folder (such as dev login).
        public var account: String?
        /// The first work prompt of the account it applies to, 1 first.
        public var onPrompt: Int
        /// The reply file to answer with, under `replies/`, such as
        /// `claude/run-limit-five-hour.json`.
        public var reply: String?
        /// The reset time the reply states is the moment it is played plus
        /// this many seconds.
        public var resetInSeconds: Int?
        /// How many work prompts in a row, from `onPrompt`, get the reply.
        public var times: Int?
        /// Sign the account out before its `onPrompt`-th work prompt.
        public var signOut: Bool?
        /// opencode only: play the reply file's error line as a `retry`
        /// line, and then wait as opencode does until stopped.
        public var asRetry: Bool?

        /// Answer the account's `onPrompt`-th work prompt with `reply`, and
        /// the `times - 1` after it too; never again. For opencode, with
        /// `asRetry`, the reply is played as a `retry` line.
        public static func reply(
            _ reply: String, tool: String, account: URL?, onPrompt: Int, resetInSeconds: Int? = nil,
            times: Int? = nil, asRetry: Bool? = nil
        ) -> Directive {
            Directive(
                tool: tool, account: account?.path, onPrompt: onPrompt, reply: reply,
                resetInSeconds: resetInSeconds, times: times, signOut: nil, asRetry: asRetry)
        }

        /// Sign the account out just before its `beforePrompt`-th work prompt.
        public static func signOut(tool: String, account: URL?, beforePrompt: Int) -> Directive {
            Directive(
                tool: tool, account: account?.path, onPrompt: beforePrompt, reply: nil,
                resetInSeconds: nil, times: nil, signOut: true, asRetry: nil)
        }
    }

    /// One opencode request's tokens, in its `step_finish` shape.
    public struct OpenCodeTokens: Encodable, Sendable {
        public struct Cache: Encodable, Sendable {
            public var read: Int
            public var write: Int
        }

        public var input: Int
        public var output: Int
        public var reasoning: Int
        public var cache: Cache

        public init(input: Int, output: Int, reasoning: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0) {
            self.input = input
            self.output = output
            self.reasoning = reasoning
            cache = Cache(read: cacheRead, write: cacheWrite)
        }
    }

    /// How a tool answers usage and version requests for an account (RD-8).
    public struct UsageDirective: Encodable, Sendable {
        public var tool: String
        public var account: String?
        /// An output or session fixture path relative to the stand-ins' replies folder.
        public var reply: String?
        /// A Claude settings fixture path relative to the replies folder.
        public var settings: String?
        /// Age the settings cache when writing the settings fixture.
        public var staleSettings: Bool?
        public var neverAnswers: Bool?
        /// The full text printed by the stand-in's version command.
        public var version: String?
        /// Override the Codex home returned by the session.
        public var codexHome: String?

        public init(
            tool: String, account: URL? = nil, reply: String? = nil, settings: String? = nil,
            staleSettings: Bool? = nil, neverAnswers: Bool? = nil, version: String? = nil, codexHome: URL? = nil
        ) {
            self.tool = tool
            self.account = account?.path
            self.reply = reply
            self.settings = settings
            self.staleSettings = staleSettings
            self.neverAnswers = neverAnswers
            self.version = version
            self.codexHome = codexHome?.path
        }
    }

    /// How the stand-in provider API answers a request with a fake token marker.
    public enum TokenDirective: Encodable, Sendable {
        /// A fixture path relative to the stand-ins' replies folder.
        case reply(String)
        case neverAnswers

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .reply(let file):
                try container.encode(file, forKey: .reply)
            case .neverAnswers:
                try container.encode(true, forKey: .neverAnswers)
            }
        }

        private enum CodingKeys: String, CodingKey {
            case reply, neverAnswers
        }
    }

    /// How the stand-in `agy acp` server answers JSON-RPC initialize /
    /// authenticate sessions and subsequent `-p` readiness probes.
    public struct AgyACP: Encodable, Sendable {
        public var authMethods: [String]?
        public var notifications: Bool?
        public var personalIneligibleOnPrompt: Bool?
        public var ineligibleOnStderr: Bool?
        public var ineligibleMessage: String?
        public var ineligibleJsonError: String?
        public var noAccessOnPrompt: Bool?
        public var personalError: String?
        public var businessError: String?
        public var neverAnswersAuthenticate: Bool?
        public var waitSeconds: Double?
        public var hangOnEofSeconds: Double?
        public var eofExitCode: Int?

        public init(
            authMethods: [String]? = nil, notifications: Bool? = nil, personalIneligibleOnPrompt: Bool? = nil,
            ineligibleOnStderr: Bool? = nil, ineligibleMessage: String? = nil,
            ineligibleJsonError: String? = nil, noAccessOnPrompt: Bool? = nil, personalError: String? = nil,
            businessError: String? = nil, neverAnswersAuthenticate: Bool? = nil, waitSeconds: Double? = nil,
            hangOnEofSeconds: Double? = nil, eofExitCode: Int? = nil
        ) {
            self.authMethods = authMethods
            self.notifications = notifications
            self.personalIneligibleOnPrompt = personalIneligibleOnPrompt
            self.ineligibleOnStderr = ineligibleOnStderr
            self.ineligibleMessage = ineligibleMessage
            self.ineligibleJsonError = ineligibleJsonError
            self.noAccessOnPrompt = noAccessOnPrompt
            self.personalError = personalError
            self.businessError = businessError
            self.neverAnswersAuthenticate = neverAnswersAuthenticate
            self.waitSeconds = waitSeconds
            self.hangOnEofSeconds = hangOnEofSeconds
            self.eofExitCode = eofExitCode
        }
    }

    /// Round r of review follows `reviews[r]`, then the last entry.
    public var reviews: [Review]
    /// A review does not answer until `state/<gateFile>` exists.
    public var gateFile: String?
    public var builder: Builder
    /// Every account's directives.
    public var directives: [Directive]
    public var usage: [UsageDirective]
    public var agyAcp: AgyACP?
    /// A CLI advertising direct login, with a made-up authorization URL.
    public var agyLoginURL: String?
    /// opencode: the tool-call steps before its answer (1 when nil), each
    /// step's tokens, and a pause after each in seconds.
    public var opencodeToolSteps: Int?
    public var opencodeStepTokens: OpenCodeTokens?
    public var opencodeStepSeconds: Double?
    /// opencode: after its tool-call steps, an error line with this status
    /// and exit 1, instead of the answer.
    public var opencodeErrorStatus: Int?

    public init(
        reviews: [Review] = [], gateFile: String? = nil, builder: Builder = .evidence,
        directives: [Directive] = [], usage: [UsageDirective] = [], agyAcp: AgyACP? = nil,
        opencodeToolSteps: Int? = nil, opencodeStepTokens: OpenCodeTokens? = nil,
        opencodeStepSeconds: Double? = nil, opencodeErrorStatus: Int? = nil
    ) {
        self.opencodeErrorStatus = opencodeErrorStatus
        self.reviews = reviews
        self.gateFile = gateFile
        self.builder = builder
        self.directives = directives
        self.usage = usage
        self.agyAcp = agyAcp
        self.opencodeToolSteps = opencodeToolSteps
        self.opencodeStepTokens = opencodeStepTokens
        self.opencodeStepSeconds = opencodeStepSeconds
    }
}

/// One run of a provider's stand-in tool.
public struct StandInCall: Decodable, Sendable {
    /// What the process that started a token harness's run shows of a
    /// token (FR-069): its program's name, whether its arguments and
    /// environment were read, and whether either holds a made-up token.
    public struct Parent: Decodable, Sendable {
        public let program: String
        public let read: Bool
        public let holdsToken: Bool

        enum CodingKeys: String, CodingKey {
            case program, read
            case holdsToken = "holds_token"
        }
    }

    public let tool: String
    public let argv: [String]
    public let cwd: String
    public let env: [String: String]
    /// Recorded for a token harness only; nil for a login's tool.
    public let parent: Parent?
}

/// One start of the stand-in runner.
/// What `token_runner.sh` saw of its standard input: sizes, never bytes.
public struct StandInTokenRunnerStart: Decodable, Sendable {
    public let pid: Int32
    public let stdinIsDevNull: Bool
    public let inputBytes: Int
    public let inputLines: Int
    public let endsWithNewline: Bool
    public let holdsMarker: Bool
    /// For each whole line, whether it holds the test's marker.
    public let linesHoldingMarker: [Bool]
    /// The first line when it is a seat token (`lvs_`), else nil.
    public let seatTokenLine: String?
    public let argv: [String]
    public let env: [String: String]

    enum CodingKeys: String, CodingKey {
        case pid, argv, env
        case stdinIsDevNull = "stdin_is_dev_null"
        case inputBytes = "input_bytes"
        case inputLines = "input_lines"
        case endsWithNewline = "ends_with_newline"
        case holdsMarker = "holds_marker"
        case linesHoldingMarker = "lines_holding_marker"
        case seatTokenLine = "seat_token_line"
    }
}

public struct StandInRunnerStart: Decodable, Sendable {
    public let argv: [String]
    public let env: [String: String]
    public let cwd: String
    public let pid: Int32
    public let childPid: Int32
    /// The first line of its standard input, where the helper writes the
    /// seat token; nil when none arrived.
    public let stdinFirstLine: String?

    enum CodingKeys: String, CodingKey {
        case argv, env, cwd, pid
        case childPid = "child_pid"
        case stdinFirstLine = "stdin_first_line"
    }
}
