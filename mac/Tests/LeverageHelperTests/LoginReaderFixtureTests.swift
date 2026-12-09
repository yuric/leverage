import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

struct LoginReaderFixtureTests {
    struct Reply: Decodable {
        struct Meta: Decodable {
            struct ExpectedReading: Decodable {
                let state: ReadingState
                let figures: [Figure]
                let resets: [Reset]?
            }

            let provider: Provider
            let kind: String
            let expect: ExpectedReading
            let now: Date?
            let fileExists: Bool?

            enum CodingKeys: String, CodingKey {
                case provider, kind, expect, now
                case fileExists = "file_exists"
            }
        }

        let meta: Meta
        let stdout: String?
        let session: [String: JSONValue]?
        let settings: JSONValue?

        func result(for method: String) throws -> Data {
            guard let result = session?[method]?["result"], result != .null else { return Data() }
            return try LeverageJSON.encoder().encode(result)
        }

        func rpcMessage(for method: String) throws -> Data {
            guard let reply = session?[method] else { return Data() }
            return try LeverageJSON.encoder().encode(reply)
        }

        static func load(_ url: URL) throws -> Reply {
            try LeverageJSON.decoder().decode(Self.self, from: Data(contentsOf: url))
        }
    }

    @Test("every login usage reply matches its expected reading",
          arguments: [Provider.claude, .codex, .gemini, .grok])
    func usageFixtures(provider: Provider) throws {
        let folder = StandIns.replies.appendingPathComponent(provider.rawValue, isDirectory: true)
        let paths = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("usage-") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        try #require(!paths.isEmpty, "\(provider.rawValue)")
        for path in paths {
            let reply = try Reply.load(path)
            let filename = "\(provider.rawValue)/\(path.lastPathComponent)"
            #expect(reply.meta.provider == provider, "\(filename)")
            #expect(reply.meta.kind == "usage", "\(filename)")
            let reading: UsageReading
            switch provider {
            case .claude:
                reading = try claudeReading(reply)
            case .codex:
                reading = try CodexUsageParser.parse(
                    rateLimits: reply.result(for: "account/rateLimits/read"),
                    usage: reply.result(for: "account/usage/read"))
            case .gemini:
                let stdout = try #require(reply.stdout)
                if stdout.isEmpty, path.lastPathComponent == "usage-signed-out.json" {
                    reading = UsageReading(state: .signedOut)
                } else {
                    reading = GeminiUsageParser.parse(Data(stdout.utf8))
                }
            case .grok:
                reading = try GrokUsageParser.parse(reply.rpcMessage(for: "_x.ai/billing"))
            default:
                Issue.record("Unexpected login provider \(provider)")
                return
            }
            #expect(reading.state == reply.meta.expect.state, "\(filename)")
            #expect(reading.figures == reply.meta.expect.figures, "\(filename)")
            #expect(reading.resets == reply.meta.expect.resets, "\(filename)")
            for figure in reading.figures {
                if figure.window == .perModel {
                    #expect(!figure.label.isEmpty && figure.label.unicodeScalars.count <= 80, "\(filename)")
                    #expect(provider.figureLabels.contains {
                        $0.localizedCaseInsensitiveContains("per model")
                            || $0.localizedCaseInsensitiveContains("per-model")
                    }, "\(filename)")
                } else {
                    #expect(provider.figureLabels.contains(figure.label), "\(filename): \(figure.label)")
                }
            }
        }
    }

    @Test("API tokens have no login usage reader",
          arguments: Provider.allCases.filter { $0.kind == .apiToken })
    func providersWithoutReaders(provider: Provider) {
        #expect(UsageReaders.reader(for: provider) == nil)
    }

    @Test("the reader and the usage source follow the harness that runs the login; a token has neither")
    func readersFollowTheHarness() {
        for provider in Provider.allCases {
            let harness = ProviderTables.generated.harness(for: provider)?.harness
            let reader = UsageReaders.reader(for: provider)
            switch harness {
            case .claudeCode: #expect(reader is ClaudeUsageReader, "\(provider)")
            case .codex: #expect(reader is CodexUsageReader, "\(provider)")
            case .agy: #expect(reader is GeminiUsageReader, "\(provider)")
            case .grok: #expect(reader is GrokUsageReader, "\(provider)")
            case .opencode, nil: #expect(reader == nil, "\(provider)")
            }
            #expect(ProviderCatalog.entry(for: provider.rawValue)?.harness == harness, "\(provider)")
        }
        #expect(ProviderCatalog.loginUsage(for: .claudeCode).arguments.value == [
            "-p", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
            "--no-session-persistence", "--permission-mode", "dontAsk",
            "--strict-mcp-config", "--setting-sources", "user", "--tools", "",
        ])
        #expect(ProviderCatalog.loginUsage(for: .codex).arguments.value == ["app-server"])
        #expect(ProviderCatalog.loginUsage(for: .agy).arguments.value == ["usage", "--json"])
        #expect(ProviderCatalog.loginUsage(for: .grok).arguments.value == ["agent", "stdio"])
    }

    private func claudeReading(_ reply: Reply) throws -> UsageReading {
        if let settings = reply.settings {
            let now = try #require(reply.meta.now)
            let data = reply.meta.fileExists == false ? Data() : try LeverageJSON.encoder().encode(settings)
            return UsageReading(state: .ok, resets: ClaudeResetCache.read(data: data, now: now))
        }
        let stdout = try #require(reply.stdout)
        return ClaudeUsageParser.parse(Data(stdout.utf8))
    }
}
