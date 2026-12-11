import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

@Suite("Login account facts", .timeLimit(.minutes(Patience.minutes(1))))
struct AccountFactsTests {
    @Test("Verify returns Claude's plan and email without logging the status reply")
    func claudeFacts() async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        try rig.tools.signIn("claude", accountFolder: folder)
        let tool = rig.tools.tool("claude")
        let original = rig.tools.tool("claude-original")
        try FileManager.default.moveItem(at: tool, to: original)
        let script = """
        #!/bin/sh
        if [ "$1" = auth ] && [ "$2" = status ]; then
          printf '%s\\n' '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"max","email":"\(StandIns.statusEmail)","orgName":"\(StandIns.statusOrganisation)"}'
        else
          exec "$(dirname "$0")/claude-original" "$@"
        fi
        """
        try Data(script.utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let log = CapturedLog()

        let result = await verify(.claude, credential: credential, rig: rig, log: log.log)

        #expect(result.outcome == .finished)
        #expect(result.plan == "max")
        #expect(result.accountEmail == StandIns.statusEmail)
        #expect(!log.text.contains(StandIns.statusEmail))
        #expect(!log.text.contains(StandIns.statusOrganisation))
        #expect(!log.text.contains("subscriptionType"))
    }

    @Test("Verify reads facts only for a known Codex version", arguments: [true, false])
    func codexFacts(known: Bool) async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        try rig.tools.signIn("codex", accountFolder: folder)
        try rig.tools.write(scenario: .init(usage: [
            .init(tool: "codex", version: known ? "codex-cli 0.169.0" : "codex-cli 0.1.0"),
            .init(tool: "codex", account: folder, reply: "codex/usage-both-windows.json"),
        ]))
        let log = CapturedLog()

        let result = await verify(.codex, credential: credential, rig: rig, log: log.log)

        #expect(result.outcome == .finished)
        let calls = try rig.tools.calls()
        #expect(calls.filter { $0.argv == ["app-server"] }.count == (known ? 1 : 0))
        if known {
            let reply = try LoginReaderFixtureTests.Reply.load(
                StandIns.replies.appendingPathComponent("codex/usage-both-windows.json"))
            struct AccountResult: Decodable {
                struct Account: Decodable {
                    let planType: String
                    let email: String
                }

                let account: Account
            }
            let account = try JSONDecoder().decode(AccountResult.self, from: reply.result(for: "account/read")).account
            #expect(result.plan == account.planType)
            #expect(result.accountEmail == account.email)
            #expect(!log.text.contains(account.email))
            #expect(!log.text.contains("requiresOpenaiAuth"))
        } else {
            #expect(result.plan == nil)
            #expect(result.accountEmail == nil)
        }
    }

    @Test("Verify returns neither account fact for Gemini", arguments: [Provider.gemini])
    func providersWithoutFacts(provider: Provider) async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        try rig.tools.signIn("agy", accountFolder: folder)
        let log = CapturedLog()

        let result = await verify(provider, credential: credential, rig: rig, log: log.log)

        #expect(result.outcome == .finished)
        #expect(result.plan == nil)
        #expect(result.accountEmail == nil)
        #expect(!log.text.contains(StandIns.statusEmail))
    }

    @Test("Verify reads facts only for a known Grok version", arguments: [true, false])
    func grokFacts(known: Bool) async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        try rig.tools.signIn("grok", accountFolder: folder)
        let reply = try Self.grokFactsReply(rig.tools)
        try rig.tools.write(scenario: .init(usage: [
            .init(tool: "grok", version: known ? "grok 1.0.106" : "grok 0.1.0"),
            .init(tool: "grok", account: folder, reply: reply),
        ]))
        let log = CapturedLog()

        let result = await verify(.grok, credential: credential, rig: rig, log: log.log)

        #expect(result.outcome == .finished)
        let calls = try rig.tools.calls()
        let stdioCalls = calls.filter { $0.argv == ["agent", "stdio"] }
        #expect(stdioCalls.count == (known ? 1 : 0))
        if known {
            let cwd = try #require(stdioCalls.first?.cwd)
            #expect(cwd != rig.settings.supportFolder.path)
            #expect(!FileManager.default.fileExists(atPath: cwd))
            #expect(result.plan == "standin-grok-plan")
            #expect(result.accountEmail == StandIns.statusEmail)
            #expect(!log.text.contains(StandIns.statusEmail))
            #expect(!log.text.contains("subscription_tier"))
        } else {
            #expect(result.plan == nil)
            #expect(result.accountEmail == nil)
        }
    }

    @Test("Verify reads Grok facts for newer same-major versions and skips older or next-major versions",
          arguments: [("grok 1.0.107", true), ("grok 1.0.105", false), ("grok 2.0.0", false)])
    func grokFactsSemverGate(version: String, shouldRead: Bool) async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        try rig.tools.signIn("grok", accountFolder: folder)
        let reply = try Self.grokFactsReply(rig.tools)
        try rig.tools.write(scenario: .init(usage: [
            .init(tool: "grok", version: version),
            .init(tool: "grok", account: folder, reply: reply),
        ]))
        let log = CapturedLog()

        let result = await verify(.grok, credential: credential, rig: rig, log: log.log)

        #expect(result.outcome == .finished)
        let stdioCalls = try rig.tools.calls().filter { $0.argv == ["agent", "stdio"] }
        #expect(stdioCalls.count == (shouldRead ? 1 : 0))
        #expect(result.plan == (shouldRead ? "standin-grok-plan" : nil))
        #expect(result.accountEmail == (shouldRead ? StandIns.statusEmail : nil))
    }

    @Test("Grok facts drop oversized or empty fields independently")
    func grokFactBounds() {
        let longPlan = String(repeating: "p", count: 41)
        let longEmail = String(repeating: "e", count: 255)
        let planTooLong = AccountFacts.grokFacts(
            authInfo: Data(#"{"user":{"email":"\#(StandIns.statusEmail)"}}"#.utf8),
            billing: Data(#"{"subscription_tier":"\#(longPlan)"}"#.utf8))
        #expect(planTooLong.plan == nil)
        #expect(planTooLong.email == StandIns.statusEmail)

        let emailTooLong = AccountFacts.grokFacts(
            authInfo: Data(#"{"email":"\#(longEmail)"}"#.utf8),
            billing: Data(#"{"subscriptionTier":"supergrok"}"#.utf8))
        #expect(emailTooLong.plan == "supergrok")
        #expect(emailTooLong.email == nil)

        let empty = AccountFacts.grokFacts(
            authInfo: Data(#"{"email":""}"#.utf8),
            billing: Data(#"{"subscription_tier":""}"#.utf8))
        #expect(empty.plan == nil)
        #expect(empty.email == nil)
    }

    @Test("plan and email reject or redact NUL bytes, newlines, ANSI escapes, home paths, and tokens")
    func sanitizesPlanAndEmail() {
        let withControl = AccountFacts.claudeStatus(Data("""
            {"loggedIn":true,"subscriptionType":"m\\u0000ax\\npro\\u001b[31m","email":"person@example.invalid\\u0000"}
            """.utf8))
        #expect(withControl.plan == "max pro")
        #expect(withControl.email == nil)

        let newlineEmail = AccountFacts.claudeStatus(Data("""
            {"loggedIn":true,"subscriptionType":"pro","email":"person@example.invalid\\n"}
            """.utf8))
        #expect(newlineEmail.plan == "pro")
        #expect(newlineEmail.email == nil)

        let whitespaceEmail = AccountFacts.grokFacts(
            authInfo: Data(#"{"email":"person name@example.invalid"}"#.utf8),
            billing: Data(#"{"subscription_tier":"Free"}"#.utf8))
        #expect(whitespaceEmail.plan == "Free")
        #expect(whitespaceEmail.email == nil)

        let claudeKey = "sk-" + String(repeating: "Z", count: 19) + "1"
        let secretPlan = AccountFacts.claudeStatus(Data("""
            {"loggedIn":true,"subscriptionType":"/Users/made-up/max \(claudeKey)","email":"owner@example.invalid"}
            """.utf8))
        #expect(secretPlan.plan == "/Users/[removed]/max [removed]")
        #expect(secretPlan.email == "owner@example.invalid")

        let grokKey = "xai-" + String(repeating: "Z", count: 19) + "1"
        let tokenInEmail = AccountFacts.grokFacts(
            authInfo: Data(#"{"email":"\#(grokKey)"}"#.utf8),
            billing: Data(#"{"subscription_tier":"x-api-key: secret123"}"#.utf8))
        #expect(tokenInEmail.plan == "x-api-key: [removed]")
        #expect(tokenInEmail.email == "[removed]")

        let homePathEmail = AccountFacts.grokFacts(
            authInfo: Data(#"{"email":"/Users/made-up/account"}"#.utf8),
            billing: nil)
        #expect(homePathEmail.email == "/Users/[removed]/account")

        let gluedPlan = AccountFacts.claudeStatus(Data("""
            {"loggedIn":true,"subscriptionType":"pro\\u001b[31m\(claudeKey)","email":"owner@example.invalid"}
            """.utf8))
        #expect(gluedPlan.plan == "pro[removed]")

        let gluedHomePlan = AccountFacts.claudeStatus(Data("""
            {"loggedIn":true,"subscriptionType":"pro\\u001b[31m/Users/made-up/work","email":"owner@example.invalid"}
            """.utf8))
        #expect(gluedHomePlan.plan == "pro/Users/[removed]/work")

        let gluedHeaderPlan = AccountFacts.claudeStatus(Data("""
            {"loggedIn":true,"subscriptionType":"pro\\u0000x-api-key: rawSecret123","email":"owner@example.invalid"}
            """.utf8))
        #expect(gluedHeaderPlan.plan == "prox-api-key: [removed]")

        let splitTokenPlan = AccountFacts.claudeStatus(Data("""
            {"loggedIn":true,"subscriptionType":"sk-\\u001b[31m\(String(repeating: "Z", count: 19))1","email":"owner@example.invalid"}
            """.utf8))
        #expect(splitTokenPlan.plan == "[removed]")
    }

    @Test("Claude status drops oversized fields independently and ignores signed-out replies")
    func fieldBounds() {
        let longPlan = String(repeating: "p", count: 41)
        let longEmail = String(repeating: "e", count: 255)
        let planTooLong = AccountFacts.claudeStatus(Data("""
            {"loggedIn":true,"subscriptionType":"\(longPlan)","email":"\(StandIns.statusEmail)"}
            """.utf8))
        #expect(planTooLong.plan == nil)
        #expect(planTooLong.email == StandIns.statusEmail)
        let emailTooLong = AccountFacts.claudeStatus(Data("""
            {"loggedIn":true,"subscriptionType":"max","email":"\(longEmail)"}
            """.utf8))
        #expect(emailTooLong.plan == "max")
        #expect(emailTooLong.email == nil)
        let signedOut = AccountFacts.claudeStatus(Data("""
            {"loggedIn":false,"subscriptionType":"max","email":"\(StandIns.statusEmail)"}
            """.utf8))
        #expect(signedOut.plan == nil)
        #expect(signedOut.email == nil)
    }

    @Test("account fact bounds use the same Unicode character counts as the API")
    func unicodeFieldBounds() {
        let component = "e\u{0301}"
        let plan = String(repeating: component, count: 21)
        let email = String(repeating: component, count: 128)
        let facts = AccountFacts.claudeStatus(Data("""
            {"loggedIn":true,"subscriptionType":"\(plan)","email":"\(email)"}
            """.utf8))
        #expect(facts.plan == nil)
        #expect(facts.email == nil)
    }

    private func verify(_ provider: Provider, credential: UUID, rig: HelperRig, log: Log) async -> HelperRequestResult {
        let checks = AddChecks(
            api: rig.api, settings: rig.settings, timings: fastTimings, prober: FixedPrompt(answer: true),
            log: log, facts: AccountFacts(testedCodexVersions: ["0.169.0"], testedGrokVersions: ["1.0.106"]))
        return await checks.verify(helperRequest(
            .verify, credential: credential, params: .init(provider: provider, credentialKind: .login)))
    }

    private static func grokFactsReply(_ tools: StandInTools) throws -> String {
        let source = tools.replies.appendingPathComponent("grok/usage-ok.json")
        let dest = "grok/usage-facts-test.json"
        var fixture = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: source))
        guard case .object(var session) = fixture["session"],
              case .object(var billing) = session["_x.ai/billing"]?["result"] else {
            return "grok/usage-ok.json"
        }
        session["_x.ai/auth/info"] = .object(["result": .object(["email": .string(StandIns.statusEmail)])])
        billing["subscription_tier"] = .string("standin-grok-plan")
        session["_x.ai/billing"] = .object(["result": .object(billing)])
        fixture["session"] = .object(session)
        try JSONEncoder().encode(fixture).write(to: tools.replies.appendingPathComponent(dest), options: .atomic)
        return dest
    }
}
