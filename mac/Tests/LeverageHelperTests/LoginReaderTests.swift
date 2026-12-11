import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite("Login readers", .timeLimit(.minutes(Patience.minutes(1))))
struct LoginReaderTests {
    @Test("signed-out accounts stop appropriately per provider",
          arguments: [Provider.claude, .codex, .gemini, .grok])
    func signedOut(provider: Provider) async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let entry = try #require(ProviderCatalog.entry(for: provider.rawValue))
        if entry.accountFolderVariable.value != nil {
            _ = try rig.folders.createFresh(for: credential)
        }
        let (tool, version) = standIn(for: provider)
        try rig.tools.write(scenario: .init(usage: [.init(tool: tool, version: version)]))
        let readings = UsageReadTests.recordReadings(rig)

        let result = await usageRead(rig).run(loginRequest(credential, provider: provider))

        #expect(result.outcome == .finished)
        let reading = try #require(readings.value.first)
        #expect(reading.state == .signedOut)
        #expect(reading.figures.isEmpty)
        #expect(reading.resets == nil)
        let calls = try rig.tools.calls()
        #expect(calls.map(\.tool).allSatisfy { $0 == tool })
        let expectedArgv: [[String]]
        switch provider {
        case .claude: expectedArgv = [["--version"], ["auth", "status"]]
        case .codex: expectedArgv = [["--version"], ["login", "status"]]
        case .grok: expectedArgv = [["--version"], ["models"]]
        case .gemini: expectedArgv = [["--version"], ["usage", "--json"]]
        default: expectedArgv = []
        }
        #expect(calls.map(\.argv) == expectedArgv)
    }

    @Test("Refresh starts no tool when no reader is registered", arguments: [Provider.claude, .gemini, .grok])
    func noReader(provider: Provider) async throws {
        let rig = try HelperRig()
        let readings = UsageReadTests.recordReadings(rig)
        let result = await usageRead(rig, readers: { _ in nil }).run(loginRequest(UUID(), provider: provider))

        #expect(result.outcome == .finished)
        let reading = try #require(readings.value.first)
        #expect(reading.state == .unavailable)
        #expect(try rig.tools.calls().isEmpty)
    }

    @Test("two uses of a provider run in distinct empty directories and use only their own account",
          arguments: [Provider.claude, .codex])
    func twoAccounts(provider: Provider) async throws {
        let rig = try HelperRig()
        let (tool, version) = standIn(for: provider)
        let ids = [UUID(), UUID()]
        let folders = try ids.map { try rig.folders.createFresh(for: $0) }
        for folder in folders {
            try rig.tools.signIn(tool, accountFolder: folder)
        }
        let replies = provider == .claude
            ? ["claude/usage-get-usage.json", "claude/usage-extra-and-resets.json"]
            : ["codex/usage-both-windows.json", "codex/usage-one-window.json"]
        let scenarios = folders.indices.map { index in
            StandInScenario.UsageDirective(
                tool: tool, account: folders[index], reply: replies[index],
                settings: provider == .claude && index == 0 ? "claude/usage-settings-empty-list.json" : nil)
        }
        try rig.tools.write(scenario: .init(usage: [.init(tool: tool, version: version)] + scenarios))
        let readings = UsageReadTests.recordReadings(rig)
        let enteredDirectories = Locked<[String]>([])
        let read = usageRead(rig, readers: { provider in
            UsageReaders.reader(for: provider).map { InspectWorkingFolder(reader: $0, entered: enteredDirectories) }
        })

        for id in ids {
            let result = await read.run(loginRequest(id, provider: provider))
            #expect(result.outcome == .finished)
        }

        let actual = readings.value
        #expect(actual.map(\.credentialID) == ids)
        try #require(actual.count == replies.count)
        for (index, (reading, name)) in zip(actual, replies).enumerated() {
            let expected = try LoginReaderFixtureTests.Reply.load(StandIns.replies.appendingPathComponent(name)).meta.expect
            #expect(reading.state == expected.state)
            #expect(reading.figures == expected.figures)
            if provider == .claude && index == 0 {
                #expect(reading.resets == [])
            } else {
                #expect(reading.resets == expected.resets)
            }
        }
        #expect(actual[0].figures != actual[1].figures)
        if provider == .claude {
            let configExists = folders.map {
                FileManager.default.fileExists(atPath: $0.appendingPathComponent(".claude.json").path)
            }
            #expect(configExists == [true, false])
        }

        let directories = enteredDirectories.value
        #expect(Set(directories).count == 2)
        let claudeArgs = try #require(ProviderCatalog.loginUsage(for: .claudeCode).arguments.value)
        let calls = try rig.tools.calls().filter { call in
            provider == .claude ? call.argv == claudeArgs : call.argv == ["app-server"]
        }
        let accountVariable = provider == .claude ? "CLAUDE_CONFIG_DIR" : "CODEX_HOME"
        #expect(calls.map { $0.env[accountVariable] } == folders.map { Optional($0.path) })
        #expect(calls.map(\.cwd) == directories)
        #expect(directories.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
        let reads = rig.support.appendingPathComponent("reads", isDirectory: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: reads.path).isEmpty)
    }

    @Test("two Gemini or Grok accounts run in distinct isolated account and working directories",
          arguments: [Provider.gemini, .grok])
    func twoGeminiOrGrokAccounts(provider: Provider) async throws {
        let rig = try HelperRig()
        let (tool, version) = standIn(for: provider)
        let ids = [UUID(), UUID()]
        let folders = try ids.map { try rig.folders.createFresh(for: $0) }
        for folder in folders {
            try rig.tools.signIn(tool, accountFolder: folder)
        }
        let replies = provider == .gemini
            ? ["gemini/usage-ok.json", "gemini/usage-disabled-bucket.json"]
            : ["grok/usage-ok.json", "grok/usage-credit-and-spend.json"]
        let scenarios = folders.indices.map { index in
            StandInScenario.UsageDirective(tool: tool, account: folders[index], reply: replies[index])
        }
        try rig.tools.write(scenario: .init(usage: [.init(tool: tool, version: version)] + scenarios))
        let readings = UsageReadTests.recordReadings(rig)
        let enteredDirectories = Locked<[String]>([])
        let read = usageRead(rig, readers: { p in
            UsageReaders.reader(for: p).map { InspectWorkingFolder(reader: $0, entered: enteredDirectories) }
        })

        for id in ids {
            let result = await read.run(loginRequest(id, provider: provider))
            #expect(result.outcome == .finished)
        }

        let actual = readings.value
        #expect(actual.map(\.credentialID) == ids)
        try #require(actual.count == replies.count)
        for (reading, name) in zip(actual, replies) {
            let expected = try LoginReaderFixtureTests.Reply.load(StandIns.replies.appendingPathComponent(name)).meta.expect
            #expect(reading.state == expected.state)
            #expect(reading.figures == expected.figures)
            #expect(reading.resets == expected.resets)
        }
        let directories = enteredDirectories.value
        #expect(Set(directories).count == 2)
        #expect(directories.allSatisfy { !FileManager.default.fileExists(atPath: $0) })

        let expectedUsageArgv = provider == .gemini ? ["usage", "--json"] : ["agent", "stdio"]
        let accountVariable = provider == .gemini ? "HOME" : "GROK_HOME"
        let calls = try rig.tools.calls().filter { $0.tool == tool && $0.argv == expectedUsageArgv }
        #expect(calls.map { $0.env[accountVariable] } == folders.map { Optional($0.path) })
        if provider == .gemini {
            #expect(calls.allSatisfy { $0.env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1" })
        }
    }

    private func usageRead(
        _ rig: HelperRig, readers: @escaping UsageReaders.Lookup = UsageReaders.reader(for:)
    ) -> UsageRead {
        var timings = fastTimings
        timings.readLimit = Patience.scaled(.seconds(45))
        return UsageRead(
            api: rig.api, settings: rig.settings, timings: timings, http: ProviderHTTP(), vault: MemoryTokenVault(),
            log: quietLog, readers: readers,
            testedVersions: { provider in
                switch provider {
                case .claude: ["2.1.340"]
                case .codex: ["0.169.0"]
                case .gemini: ["1.5.27"]
                case .grok: ["1.0.106"]
                default: []
                }
            })
    }

    private func standIn(for provider: Provider) -> (String, String) {
        switch provider {
        case .claude: ("claude", "2.1.340 (Claude Code)")
        case .codex: ("codex", "codex-cli 0.169.0")
        case .gemini: ("agy", "1.5.27")
        case .grok: ("grok", "grok 1.0.106")
        default: (provider.rawValue, "0.0.0")
        }
    }

    private struct InspectWorkingFolder: UsageReader {
        let reader: any UsageReader
        let entered: Locked<[String]>

        func read(_ account: ReaderAccount) async throws -> UsageReading {
            let files = FileManager.default
            #expect(try files.contentsOfDirectory(atPath: account.workingDirectory.path).isEmpty)
            let canonicalPath = try #require(realpath(account.workingDirectory.path, nil))
            defer { free(canonicalPath) }
            entered.update { $0.append(String(cString: canonicalPath)) }
            let reading = try await reader.read(account)
            try Data().write(to: account.workingDirectory.appendingPathComponent("reader-work"))
            return reading
        }
    }
}
