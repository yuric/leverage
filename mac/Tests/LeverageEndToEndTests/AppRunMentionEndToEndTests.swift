import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

extension LeverageEndToEnd {
    /// FR-131, owner's decision of 2026-12-03 (ADR 0032): a seat the app runs
    /// on Claude Code replies to a mention through the real runner, with its
    /// tool's read-only flags (best-effort isolation, not verified). The
    /// stand-in Claude Code refuses a mention without those flags.
    @Suite("An app-run mention reply", .timeLimit(.minutes(Patience.minutes(4))))
    struct AppRunMentionEndToEndTests {
        @Test("an app-run Claude Code seat replies to a mention through the runner, with its read-only flags")
        func appRunReply() async throws {
            let folder = try TestFolder("app-run-mention")
            let tools = try StandIns.copy(into: folder.url)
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
            let helper = try RunningHelper(token: helperToken, folder: folder, tools: tools)

            try await withCleanup {
                let claude = try await owner.addLogin(.claude, name: "Claude (app-run mention)")
                let seat = try await owner.connect("Replier", role: .builder, login: claude)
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

                // The one Claude Code run that answered it had the isolated
                // invocation's flags, a folder of its own and no seat token.
                let runs = try tools.calls().filter {
                    $0.tool == "claude" && $0.argv.contains { $0.hasPrefix("LEVERAGE MENTION") }
                }
                let run = try #require(runs.last)
                #expect(runs.count == 1)
                #expect(Self.value(after: "--tools", in: run.argv) == "")
                #expect(Self.value(after: "--permission-mode", in: run.argv) == "dontAsk")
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
