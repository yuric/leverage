import Foundation
import LeverageKit
import LeverageTestSupport
import Testing
@testable import LeverageHelper

@Suite("Gemini usage parser and reader", .timeLimit(.minutes(Patience.minutes(1))))
struct GeminiUsageParserTests {
    @Test("parses agy 1.5.27 command.data.groups with remaining_fraction inversion and secondary group labels")
    func parsesAgyPayload() {
        let json = """
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    { "id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.19046, "reset_time": "2026-12-15T02:59:42Z" },
                    { "id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0.82269, "reset_time": "2026-12-10T00:56:38Z" }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    { "id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 1 },
                    { "id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 1 }
                  ]
                }
              ]
            }
          }
        }
        """
        let reading = GeminiUsageParser.parse(Data(json.utf8))
        #expect(reading.state == .ok)
        #expect(reading.resets == nil)
        #expect(reading.figures.map(\.label) == ["Weekly", "5-hour", "Claude & GPT (Weekly)", "Claude & GPT (5h)"])
        #expect(reading.figures.map(\.window) == [.weekly, .fiveHour, .perModel, .perModel])
        #expect(reading.figures.map(\.percentUsed) == [81.0, 17.7, 0.0, 0.0])
        #expect(reading.figures[0].resetAt == UsageParsing.parseISO8601("2026-12-15T02:59:42Z"))
        #expect(reading.figures[1].resetAt == UsageParsing.parseISO8601("2026-12-10T00:56:38Z"))
        #expect(reading.figures[2].resetAt == nil)
    }

    @Test("skips disabled buckets, invalid fractions, and malformed reset_time; supports sole-group fallback")
    func edgeCasesAndValidation() {
        let json = """
        {
          "status": "SUCCESS",
          "groups": [
            {
              "name": "Default Quota",
              "buckets": [
                { "id": "weekly", "name": "Weekly", "window": "weekly", "remaining_fraction": 0.25, "reset_time": "" },
                { "id": "disabled", "name": "Disabled", "window": "5h", "disabled": true, "remaining_fraction": 0.5 },
                { "id": "neg", "name": "Negative", "window": "5h", "remaining_fraction": -0.1 },
                { "id": "over", "name": "Over", "window": "5h", "remaining_fraction": 1.1 },
                { "id": "bad-date", "name": "Bad Date", "window": "5h", "remaining_fraction": 0.5, "reset_time": "invalid" },
                { "id": "extra", "name": "Pro", "window": "model", "remaining_fraction": 0.6 }
              ]
            }
          ]
        }
        """
        let reading = GeminiUsageParser.parse(Data(json.utf8))
        #expect(reading.state == .ok)
        #expect(reading.figures.map(\.label) == ["Weekly", "Pro"])
        #expect(reading.figures.map(\.window) == [.weekly, .perModel])
        #expect(reading.figures.map(\.percentUsed) == [75.0, 40.0])
        #expect(reading.figures[0].resetAt == nil)
    }

    @Test("returns signedOut when text requests sign-in and unavailable when empty or errored")
    func signedOutAndUnavailable() {
        #expect(GeminiUsageParser.parse(Data("Please sign in to view account usage\n".utf8)) == UsageReading(state: .signedOut))
        let errorJSON = #"{"status":"ERROR","error":"Please sign in to view account usage"}"#
        #expect(GeminiUsageParser.parse(Data(errorJSON.utf8)) == UsageReading(state: .signedOut))
        let empty = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[]}}}"#
        #expect(GeminiUsageParser.parse(Data(empty.utf8)) == UsageReading(state: .unavailable))
    }

    @Test("reader passes BROWSER=false and reports signedOut on non-zero exit with sign-in message")
    func readerSetsBrowserFalseAndReadsStderr() async throws {
        let rig = try HelperRig()
        let work = try rig.folder.folder("reads")
        try rig.tools.write(scenario: .init(usage: [
            .init(tool: "agy", reply: "gemini/usage-signed-out.json"),
        ]))
        let entry = try #require(ProviderCatalog.entry(for: "gemini"))
        let tool = LocatedTool(path: rig.tools.tool("agy").path, version: "1.5.27")
        let locator = ToolLocator(settings: rig.settings, timings: fastTimings)
        let account = ReaderAccount(
            entry: entry, tool: tool, accountFolder: nil,
            environment: locator.toolEnvironment(entry, toolPath: tool.path, accountFolder: nil),
            workingDirectory: work, deadline: ContinuousClock.now + fastTimings.commandLimit)

        let reading = try await GeminiUsageReader().read(account)
        #expect(reading == UsageReading(state: .signedOut))
        let call = try #require(try rig.tools.calls().last)
        #expect(call.argv == ["usage", "--json"])
        #expect(call.env["BROWSER"] == "false")
    }
}
