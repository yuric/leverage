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

/// The runner's side of the token channel (FR-069, ADR 0024 items 4 and 8):
/// one line read once from standard input when `LEVERAGE_CREDENTIAL_KIND`
/// is `api_token`, held in memory under a mask, handed only to a harness's
/// key variable, and a run folder of mode 0700 that goes when the run ends.
@Suite("Provider token channel", .timeLimit(.minutes(Patience.minutes(1))))
struct ProviderTokenChannelTests {
    /// Made up, in the shape the other token tests use.
    static let token = "LVRG-TOKEN-6c0ffee2a9d1"
    static let marker = "LVRG-TOKEN-"
    /// Made up; the helper writes it as the first line of standard input.
    static let seatToken = "lvs_made_up_seat_token_for_tests_only"

    /// A pipe holding `bytes`; its write end stays open when `keepOpen`.
    private func makePipe(holding bytes: [UInt8], keepOpen: Bool = false) throws -> (read: Int32, write: Int32?) {
        var fds: [Int32] = [-1, -1]
        try #require(pipe(&fds) == 0)
        if !bytes.isEmpty {
            try #require(bytes.withUnsafeBytes { write(fds[1], $0.baseAddress, $0.count) } == bytes.count)
        }
        if keepOpen { return (fds[0], fds[1]) }
        close(fds[1])
        return (fds[0], nil)
    }

    private func readToken(_ text: String, keepOpen: Bool = false, timeout: Duration = .seconds(5)) throws
        -> Result<ProviderSecret, ProviderSecret.ReadFailure> {
        let fds = try makePipe(holding: Array(text.utf8), keepOpen: keepOpen)
        defer {
            close(fds.read)
            if let write = fds.write { close(write) }
        }
        do {
            return .success(try ProviderSecret.readLine(from: fds.read, timeout: timeout))
        } catch let failure as ProviderSecret.ReadFailure {
            return .failure(failure)
        }
    }

    // MARK: Reading the line

    @Test("one line is read, and nothing after its line feed")
    func readsOneLine() throws {
        let fds = try makePipe(holding: Array("\(Self.token)\nafter".utf8))
        defer { close(fds.read) }

        let secret = try ProviderSecret.readLine(from: fds.read)

        #expect(secret == ProviderSecret(Self.token))
        var rest = [UInt8](repeating: 0, count: 16)
        let count = rest.withUnsafeMutableBytes { read(fds.read, $0.baseAddress, $0.count) }
        #expect(String(decoding: rest[0..<max(0, count)], as: UTF8.self) == "after")
    }

    @Test("its description, debug description, mirror and dump print a mask, never the value")
    func masked() throws {
        let secret = try #require(try readToken("\(Self.token)\n").get())
        var dumped = ""
        dump(secret, to: &dumped)
        var dumpedOptional = ""
        dump(Optional(secret), to: &dumpedOptional)
        let printed = [
            secret.description, secret.debugDescription, String(describing: secret), String(reflecting: secret),
            "\(secret)", dumped, dumpedOptional, String(describing: Mirror(reflecting: secret).children.map(\.value)),
        ]
        for text in printed {
            #expect(!text.contains(Self.marker), "\(text)")
        }
        #expect(secret.description == "ProviderSecret(value: [removed])")
    }

    @Test("the longest token is 8 KiB; one byte more is refused")
    func boundedSize() throws {
        let longest = String(repeating: "a", count: ProviderSecret.maximumBytes)
        #expect(try readToken(longest + "\n").get() == ProviderSecret(longest))
        #expect(try readToken(longest + "a\n") == .failure(.tooLong))
        // A marker in a refused line is never in the refusal.
        let refusal = try readToken(Self.token + longest + "\n")
        #expect(refusal == .failure(.tooLong))
        #expect(!RunnerConfigurationError.providerToken(.tooLong).description.contains(Self.marker))
    }

    @Test("an empty line, an empty input and an unended line are refused")
    func emptyRefused() throws {
        #expect(try readToken("\n") == .failure(.empty))
        #expect(try readToken("") == .failure(.empty))
        #expect(try readToken(Self.token) == .failure(.empty))
    }

    @Test("a line that never ends in time is refused")
    func timedOut() throws {
        let started = ContinuousClock.now
        #expect(try readToken(Self.token, keepOpen: true, timeout: .milliseconds(300)) == .failure(.timedOut))
        #expect(try readToken("", keepOpen: true, timeout: .milliseconds(300)) == .failure(.timedOut))
        #expect(ContinuousClock.now - started < .seconds(Patience.seconds(5)))
        #expect(ProviderSecret.readTimeout == .seconds(5))
    }

    @Test("a line with a control character or bytes that are not UTF-8 is refused")
    func notText() throws {
        #expect(try readToken("LVRG-TOKEN-\t000000000000\n") == .failure(.notText))
        #expect(try readToken("LVRG-TOKEN-000000000000\r\n") == .failure(.notText))
        let fds = try makePipe(holding: [0x4C, 0xFF, 0xFE, 0x0A])
        defer { close(fds.read) }
        #expect(throws: ProviderSecret.ReadFailure.notText) { try ProviderSecret.readLine(from: fds.read) }
    }

    // MARK: The run's configuration

    /// A login of Claude's, or with `kind` `api_token` a token of
    /// OpenRouter's on a priced model, run by opencode 2.
    private func environment(_ folder: TemporaryFolder, kind: String?) throws -> [String: String] {
        let token = kind == "api_token"
        var values = [
            "LEVERAGE_API_URL": "http://127.0.0.1:49152",
            "LEVERAGE_SEAT_ROLE": "builder",
            "LEVERAGE_PROVIDER": token ? "openrouter" : "claude",
            "LEVERAGE_TOOL_PATH": token ? "/opt/example/bin/opencode" : "/opt/example/bin/claude",
            "LEVERAGE_SUPPORT_DIR": try folder.folder("support").path,
            "LEVERAGE_WORK_ROOT": folder.path("work").path,
            "HOME": folder.url.path,
            "TMPDIR": folder.url.path,
            "LANG": "en_US.UTF-8",
            "USER": "standin",
        ]
        values[EnvironmentKeys.credentialKind] = kind
        if token {
            values[EnvironmentKeys.model] = "anthropic/claude-sonnet-5.5"
            values[EnvironmentKeys.toolVersion] = "2.0.0-standin"
        }
        return values
    }

    @Test("a run on an API token reads the token once, needs no account folder and gets a run folder path")
    func tokenRun() throws {
        let folder = try TemporaryFolder(prefix: "runner-token")
        let reads = Counter()
        let configuration = try RunnerConfiguration(
            environment: try environment(folder, kind: "api_token"), readSeatToken: { Self.seatToken },
            readProviderToken: {
                reads.increment()
                return ProviderSecret(Self.token)
            })

        #expect(reads.value == 1)
        #expect(configuration.run.providerToken == ProviderSecret(Self.token))
        let tool = try #require(configuration.run.tool)
        #expect(tool.accountFolder == nil)
        let runFolder = try #require(configuration.run.runFolder)
        #expect(runFolder.deletingLastPathComponent().path == folder.path("support", "runs").path)
        #expect(UUID(uuidString: runFolder.lastPathComponent) != nil)
        // Only the path: the seat's run makes it.
        #expect(!FileManager.default.fileExists(atPath: runFolder.path))

        // The tool's environment holds no token; only the key variable does.
        for (name, value) in tool.toolEnvironment {
            #expect(!value.contains(Self.marker), "the token is in \(name)")
        }
        #expect(tool.toolEnvironment[EnvironmentKeys.credentialKind] == nil)
        #expect(tool.keyEnvironment(variable: "LEVERAGE_OPENCODE_API_KEY") == ["LEVERAGE_OPENCODE_API_KEY": Self.token])

        // Nothing the run prints holds it.
        var dumped = ""
        dump(configuration.run, to: &dumped)
        for text in [configuration.description, String(describing: configuration.run), dumped, "\(tool)"] {
            #expect(!text.contains(Self.marker), "\(text)")
        }
        #expect(configuration.description.contains("API token: [removed]"))

        // Each run has a folder of its own.
        let again = try RunConfiguration(
            environment: try environment(folder, kind: "api_token"), readProviderToken: { ProviderSecret(Self.token) })
        #expect(again.runFolder != runFolder)
    }

    @Test("a login reads no API token from standard input, has no run folder and no key variable")
    func loginRun() throws {
        let folder = try TemporaryFolder(prefix: "runner-token")
        let account = try folder.folder("account")
        for kind in [nil, "login"] {
            var values = try environment(folder, kind: kind)
            values[EnvironmentKeys.settingsDir] = account.path
            let configuration = try RunnerConfiguration(
                environment: values, readSeatToken: { Self.seatToken },
                readProviderToken: {
                    Issue.record("a login read its standard input")
                    return ProviderSecret(Self.token)
                })
            #expect(configuration.run.providerToken == nil)
            #expect(configuration.run.runFolder == nil)
            #expect(try #require(configuration.run.tool).keyEnvironment(variable: "LEVERAGE_OPENCODE_API_KEY").isEmpty)
            #expect(!configuration.description.contains("API token"))
        }
        // A login keeps the account folder rule.
        #expect(throws: RunnerConfigurationError.noAccountFolder(.claude)) {
            try RunnerConfiguration(
                environment: try environment(folder, kind: nil), readSeatToken: { Self.seatToken }, readProviderToken: {
                ProviderSecret(Self.token)
            })
        }
    }

    @Test("an unknown credential kind and a token that does not arrive are refused without the value")
    func refusals() throws {
        let folder = try TemporaryFolder(prefix: "runner-token")
        #expect(throws: RunnerConfigurationError.unsupportedCredentialKind("sometimes")) {
            try RunConfiguration(environment: try environment(folder, kind: "sometimes"), readProviderToken: {
                ProviderSecret(Self.token)
            })
        }
        for failure in [ProviderSecret.ReadFailure.empty, .tooLong, .timedOut, .notText, .readFailed(EIO)] {
            #expect(throws: RunnerConfigurationError.providerToken(failure)) {
                try RunConfiguration(environment: try environment(folder, kind: "api_token"), readProviderToken: {
                    throw failure
                })
            }
            #expect(!RunnerConfigurationError.providerToken(failure).description.contains(Self.marker))
        }
    }

    // MARK: The runner program

    /// The products folder this test program was built into, which holds
    /// the `LeverageRunner` program `swift test` built with it.
    private static func runnerProgram() throws -> URL {
        #if canImport(Darwin)
        var info = Dl_info()
        try #require(dladdr(#dsohandle, &info) != 0)
        var url = URL(fileURLWithPath: String(cString: try #require(info.dli_fname))).resolvingSymlinksInPath()
        #else
        var url = URL(fileURLWithPath: try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe"))
        #endif
        let program = url
        while url.path != "/", url.pathExtension != "xctest" { url.deleteLastPathComponent() }
        let products = url.path == "/" ? program.deletingLastPathComponent() : url.deletingLastPathComponent()
        let runner = products.appendingPathComponent("LeverageRunner")
        try #require(FileManager.default.isExecutableFile(atPath: runner.path), "\(runner.path) is not built")
        return runner
    }

    /// What `ps -E` shows of a running process's startup environment; on
    /// Linux, its environ file.
    private static func startupEnvironment(of pid: pid_t) async throws -> String {
        #if canImport(Darwin)
        let result = await (try Subprocess.start(SubprocessRequest(
            executable: "/bin/ps", arguments: ["-E", "-ww", "-o", "command=", "-p", String(pid)],
            environment: ["PATH": "/usr/bin:/bin"], timeLimit: Patience.scaled(.seconds(20))))).wait()
        return String(decoding: result.standardOutput, as: UTF8.self)
        #else
        let data = try Data(contentsOf: URL(fileURLWithPath: "/proc/\(pid)/environ"))
        return String(decoding: data.map { $0 == 0 ? 0x20 : $0 }, as: UTF8.self)
        #endif
    }

    /// It proves the built runner starts with both tokens given on standard
    /// input alone, and that `ps` shows neither in that process's startup
    /// environment; it says nothing of other ways to read a process.
    @Test("the runner program starts with its seat token and API token on standard input alone")
    func runnerProgramTokensOnStandardInput() async throws {
        let folder = try TemporaryFolder(prefix: "runner-token")
        let tools = try StandIns.copy(into: folder.url)
        var values = try environment(folder, kind: "api_token")
        values[EnvironmentKeys.toolPath] = tools.tool("opencode").path
        values[EnvironmentKeys.toolDir] = tools.bin.path
        // Nothing answers here, so the run only waits to be stopped.
        values[EnvironmentKeys.apiURL] = "http://127.0.0.1:9"
        let runs = RunFolders.root(supportFolder: try #require(values[EnvironmentKeys.supportDir]))

        let request = SubprocessRequest(
            executable: try Self.runnerProgram().path, arguments: [], environment: values,
            timeLimit: Patience.scaled(.seconds(60)), gracePeriod: .seconds(10))
        #expect(!request.environment.values.contains { $0.contains(Self.seatToken) })
        let runner = try await Subprocess.start(request, input: Data("\(Self.seatToken)\n\(Self.token)\n".utf8))
        defer { runner.stop() }

        // Started: it read both lines and made its run folder.
        let made = await eventually {
            ((try? FileManager.default.contentsOfDirectory(atPath: runs.path)) ?? []).count == 1
        }
        try #require(made, "the runner did not start")
        let shown = try await Self.startupEnvironment(of: runner.processID)
        try #require(shown.contains("LEVERAGE_SEAT_ROLE=builder"), "the probe shows no environment here")
        #expect(!shown.contains(Self.seatToken))
        #expect(!shown.contains(Self.marker))

        kill(runner.processID, SIGTERM)
        let result = await runner.wait()
        let printed = String(decoding: result.standardError + result.standardOutput, as: UTF8.self)
        #expect(printed.contains("seat token: [removed]"))
        #expect(!printed.contains(Self.seatToken))
        #expect(!printed.contains(Self.marker))
    }

    @Test("the runner reads the token from standard input, makes its run folder 0700 and removes it on SIGTERM")
    func runnerProgramRunFolder() async throws {
        let folder = try TemporaryFolder(prefix: "runner-token")
        let tools = try StandIns.copy(into: folder.url)
        var values = try environment(folder, kind: "api_token")
        values[EnvironmentKeys.toolPath] = tools.tool("opencode").path
        values[EnvironmentKeys.toolDir] = tools.bin.path
        // Nothing answers here, so the run only waits to be stopped.
        values[EnvironmentKeys.apiURL] = "http://127.0.0.1:9"
        let support = URL(fileURLWithPath: try #require(values[EnvironmentKeys.supportDir]))
        let runs = RunFolders.root(supportFolder: support.path)

        let request = SubprocessRequest(
            executable: try Self.runnerProgram().path, arguments: [], environment: values,
            timeLimit: Patience.scaled(.seconds(60)), gracePeriod: .seconds(10))
        #expect(!request.arguments.contains { $0.contains(Self.marker) })
        #expect(!request.environment.values.contains { $0.contains(Self.marker) })
        let runner = try await Subprocess.start(request, input: Data("\(Self.seatToken)\n\(Self.token)\n".utf8))
        defer { runner.stop() }

        let made = await eventually {
            ((try? FileManager.default.contentsOfDirectory(atPath: runs.path)) ?? []).count == 1
        }
        try #require(made, "the runner made no run folder")
        let name = try #require(try FileManager.default.contentsOfDirectory(atPath: runs.path).first)
        let attributes = try FileManager.default.attributesOfItem(atPath: runs.appendingPathComponent(name).path)
        #expect(attributes[.posixPermissions] as? Int == 0o700)
        #expect(UUID(uuidString: name) != nil)

        kill(runner.processID, SIGTERM)
        let result = await runner.wait()

        #expect(result.endedBy == nil, "the runner did not end by itself after SIGTERM")
        #expect(try FileManager.default.contentsOfDirectory(atPath: runs.path).isEmpty)
        let printed = String(decoding: result.standardError + result.standardOutput, as: UTF8.self)
        #expect(printed.contains("API token: [removed]"))
        #expect(!printed.contains(Self.marker))
    }

    @Test("the runner refuses an oversized token and makes no run folder")
    func runnerProgramOversized() async throws {
        let folder = try TemporaryFolder(prefix: "runner-token")
        let tools = try StandIns.copy(into: folder.url)
        var values = try environment(folder, kind: "api_token")
        values[EnvironmentKeys.toolPath] = tools.tool("opencode").path
        values[EnvironmentKeys.toolDir] = tools.bin.path
        let support = URL(fileURLWithPath: try #require(values[EnvironmentKeys.supportDir]))

        let oversized = "\(Self.seatToken)\n" + Self.token
            + String(repeating: "f", count: ProviderSecret.maximumBytes) + "\n"
        let result = await (try Subprocess.start(
            SubprocessRequest(
                executable: try Self.runnerProgram().path, arguments: [], environment: values,
                timeLimit: Patience.scaled(.seconds(60))),
            input: Data(oversized.utf8))).wait()

        #expect(result.termination == .exited(RunnerExit.configuration.rawValue))
        let printed = String(decoding: result.standardError + result.standardOutput, as: UTF8.self)
        #expect(printed.contains("longer than 8192 bytes"))
        #expect(!printed.contains(Self.marker))
        #expect(!FileManager.default.fileExists(atPath: RunFolders.root(supportFolder: support.path).path))
    }
}
