import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

extension LeverageEndToEnd {
    /// FR-131, the owner's decisions of 2026-12-03 (ADR 0033): a seat the app
    /// runs replies to a mention through the real helper and runner, with its
    /// harness's isolated invocation (best-effort isolation, not verified).
    /// Each stand-in refuses a mention without that invocation or outside a
    /// folder the runner made for it. opencode, which needs an API token and
    /// the stand-in provider, is covered at the runner's level
    /// (`IsolatedRunStandInTests`).
    @Suite("An app-run mention reply", .timeLimit(.minutes(Patience.minutes(4))))
    struct AppRunMentionEndToEndTests {
        struct Case: Sendable, CustomTestStringConvertible {
            let provider: Provider
            let tool: String
            var testDescription: String { tool }
        }

        static let cases = [
            Case(provider: .claude, tool: "claude"), Case(provider: .codex, tool: "codex"),
            Case(provider: .gemini, tool: "agy"), Case(provider: .grok, tool: "grok"),
        ]

        @Test("an app-run seat replies to a mention through the runner, with its harness's isolated invocation",
              arguments: cases)
        func appRunReply(_ test: Case) async throws {
            let folder = try TestFolder("app-run-mention-\(test.tool)")
            let tools = try StandIns.copy(into: folder.url)
            // Antigravity has no sign-in command: one sign-in for the Mac,
            // made before the helper checks the login.
            if test.tool == "agy" { try tools.signIn("agy") }
            let owner = try await EndToEnd.owner()
            try folder.record(secrets: [
                EndToEnd.ownerPassword, owner.transport.token ?? "",
                StandIns.statusEmail, StandIns.statusOrganisation,
            ].filter { !$0.isEmpty })

            guard let helperToken = try await owner.issueHelperToken(
                name: "End-to-end Mac", idempotencyKey: IdempotencyKey().value) else {
                throw EndToEndFailure("issue_helper_token answered no token")
            }
            try folder.record(secrets: [helperToken])
            let helper = try await RunningHelper(token: helperToken, folder: folder, tools: tools)

            try await withCleanup {
                let login = try await owner.addLogin(test.provider, name: "\(test.tool) (app-run mention)")
                let seat = try await owner.connect("Replier \(test.tool)", role: .builder, login: login)
                try await owner.waitUntilRunning([seat])
                // The runner declares mention on startup and takes the mention at its next poll.
                let opening = "Please read this, \(folder.url.lastPathComponent)."
                let outcome = try await owner.postChatMessage(
                    .init(text: opening, mentionedSeatIDs: [seat]), key: IdempotencyKey())
                let mention = try #require(try outcome.completedResult()?.mentionIDs.first)

                try await eventually("the mention was replied to", deadline: Patience.seconds(120)) {
                    let chat = try await owner.ownerChat(before: nil)
                    let row = chat.messages.first { $0.mentions.contains { $0.id == mention } }
                    return row?.mentions.first { $0.id == mention }?.state == .replied
                }
                let chat = try await owner.ownerChat(before: nil)
                let reply = try #require(chat.messages.first { $0.replyToMentionID == mention })
                #expect(reply.message.authorSeatID == seat)
                #expect(reply.message.text == "The stand-in read the message.")

                // The one run that answered it had the isolated invocation,
                // a folder of its own outside the work root and no seat token.
                let runs = try tools.calls().filter {
                    $0.tool == test.tool && $0.argv.contains { $0.hasPrefix("LEVERAGE MENTION") }
                }
                let run = try #require(runs.last)
                #expect(runs.count == 1)
                switch test.tool {
                case "claude":
                    #expect(Self.value(after: "--tools", in: run.argv) == "")
                    #expect(Self.value(after: "--permission-mode", in: run.argv) == "dontAsk")
                case "codex":
                    #expect(Self.value(after: "--sandbox", in: run.argv) == "read-only")
                case "grok":
                    #expect(Self.value(after: "--permission-mode", in: run.argv) == "plan")
                default:
                    // Antigravity has no restricting flag: no --mode at all.
                    #expect(!run.argv.contains("--mode"))
                }
                #expect(URL(fileURLWithPath: run.cwd).lastPathComponent.hasPrefix("leverage-mention-"))
                #expect(run.env[EnvironmentKeys.seatToken] == nil)
                #expect(!run.env.keys.contains { $0.hasPrefix("LEVERAGE_") })

                try await owner.stopAndWait(seat: seat)
            } cleanup: {
                await helper.stop()
            }
        }

        static func value(after flag: String, in argv: [String]) -> String? {
            guard let index = argv.firstIndex(of: flag), argv.indices.contains(index + 1) else { return nil }
            return argv[index + 1]
        }
    }
}
