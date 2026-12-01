import Foundation
@testable import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// The app's filters and checks read the provider and harness tables, not
/// provider names (ADR 0022, PRD FR-062, FR-063): with made-up descriptors,
/// each one follows the tables.
@MainActor
@Suite("The app follows the provider tables")
struct ProviderTablesAppTests {
    private let claude = Fixtures.credential(Fixtures.loginID, name: "Personal", provider: .claude, position: 1)
    private let codex = Fixtures.credential(Fixtures.secondLoginID, name: "Team", provider: .codex, position: 2)
    private let gemini = Fixtures.credential(Fixtures.geminiLoginID, name: "Work", provider: .gemini, position: 3)

    private func connect(_ tables: ProviderTables, logins: [CredentialWithReading]) -> ConnectAgentModel {
        let owner = Fixtures.owner(credentials: CredentialsList(credentials: logins, asOfSeq: 5))
        return ConnectAgentModel(api: owner, copy: { _ in }, onConnected: {}, tables: tables)
    }

    private func change(_ tables: ProviderTables, role: SeatRole) -> ChangeAgentModel {
        let seat = Fixtures.seat(
            Fixtures.builderID, name: "Claude, Personal", role: role, provider: .claude,
            credential: Fixtures.loginID, run: .stopped)
        let logins = [claude, codex, gemini].map(ConnectAgentModel.LoginChoice.init)
        return ChangeAgentModel(api: FakeOwnerAPI(), seat: seat, logins: logins, onChanged: {}, tables: tables)
    }

    @Test("Connect hides from a Reviewer the logins of a made-up harness that cannot review")
    func connectReviewerFollowsCanReview() async {
        let model = connect(.madeUp(harnessFor: .claude, canReview: false), logins: [claude, codex, gemini])
        await model.load()
        #expect(model.logins.map(\.provider) == [.claude, .codex, .gemini])
        model.role = .reviewer
        #expect(model.logins.map(\.provider) == [.codex])
        #expect(model.geminiHiddenForReviewer)
    }

    @Test("Connect offers a Reviewer every login when every harness can review")
    func connectReviewerAllCanReview() async {
        let model = connect(.madeUp(harnessFor: .gemini, canReview: true), logins: [claude, codex, gemini])
        await model.load()
        model.role = .reviewer
        #expect(model.logins.map(\.provider) == [.claude, .codex, .gemini])
        #expect(!model.geminiHiddenForReviewer)
    }

    @Test("Connect offers only credentials that run work, and starts on the first provider that does")
    func connectFollowsRunsWork() async {
        let model = connect(.madeUp(provider: .claude, runsWork: false, singleLogin: false), logins: [claude, codex])
        #expect(model.provider == .codex)
        await model.load()
        #expect(model.logins.map(\.provider) == [.codex])
        #expect(connect(.generated, logins: []).provider == .claude)
    }

    @Test("a made-up token that carries out work is offered by Connect and still has no Sign in again")
    func tokenThatRunsWork() async {
        let id = UUID(uuidString: "abababab-7777-4777-8777-abababababab")!
        let token = CredentialWithReading(
            credential: Credential(
                id: id, kind: .apiToken, provider: .openrouter, name: "Router", state: .signedOut, position: 3),
            reading: nil)
        let tables = ProviderTables.madeUp(provider: .openrouter, runsWork: true, singleLogin: false)
        let model = connect(tables, logins: [claude, token])
        await model.load()
        #expect(model.logins.map(\.id) == [Fixtures.loginID, id])
        #expect(await connectedIDs(.generated, logins: [claude, token]) == [Fixtures.loginID])
        let row = CredentialRow(token, now: Date())
        #expect(!row.canSignInAgain)
        #expect(!row.actions.contains(.signInAgain))
    }

    private func connectedIDs(_ tables: ProviderTables, logins: [CredentialWithReading]) async -> [UUID] {
        let model = connect(tables, logins: logins)
        await model.load()
        return model.logins.map(\.id)
    }

    @Test("Change hides from a Reviewer the logins of a made-up harness that cannot review")
    func changeReviewerFollowsCanReview() {
        let tables = ProviderTables.madeUp(harnessFor: .codex, canReview: false)
        #expect(change(tables, role: .builder).loginChoices.map(\.provider) == [.claude, .codex, .gemini])
        let reviewer = change(tables, role: .reviewer)
        #expect(reviewer.loginChoices.map(\.provider) == [.claude])
        #expect(reviewer.geminiHiddenForReviewer)
    }

    @Test("Add credential marks a provider added only when the tables make it a single login")
    func addFollowsSingleLogin() async {
        let owner = Fixtures.owner(credentials: CredentialsList(credentials: [claude, gemini], asOfSeq: 4))
        let model = AddCredentialModel(
            api: owner, onAdded: {}, timing: .quick, helper: FakeAppRuntime().helper,
            tables: .madeUp(provider: .claude, runsWork: true, singleLogin: true))
        await model.load()
        #expect(model.providers.filter(\.isAdded).map(\.provider) == [.claude, .gemini])

        let generated = AddCredentialModel(api: owner, onAdded: {}, timing: .quick, helper: FakeAppRuntime().helper)
        await generated.load()
        #expect(generated.providers.filter(\.isAdded).map(\.provider) == [.gemini])
    }

    @Test("the setup assistant's review notes follow the harness's canReview")
    func setupFollowsCanReview() async {
        let list = CredentialsList(credentials: [claude, gemini], asOfSeq: 3)
        let made = await AssistantRig.make(
            credentials: list, choice: .started, tables: .madeUp(harnessFor: .gemini, canReview: true))
        #expect(made.model.agentRows.map(\.cannotReview) == [false, false])
        #expect(made.model.agentNote == nil)
        #expect(made.model.tiles.allSatisfy { $0.note == nil })

        let generated = await AssistantRig.make(credentials: list, choice: .started)
        #expect(generated.model.agentRows.map(\.cannotReview) == [false, true])
        #expect(generated.model.tiles.filter { $0.note != nil }.map(\.provider) == [.gemini])
    }

    @Test("names come from the descriptors: the provider's and its harness's")
    func names() {
        for provider in Provider.allCases {
            #expect(ProviderNames.name(provider) == provider.descriptor.displayName)
        }
        #expect(ProviderNames.logins.map(ProviderNames.tool) == ["Claude Code", "Codex", "Antigravity", "Grok Build"])
        // A token runs on opencode (ADR 0024 item 5).
        #expect(ProviderNames.tool(.openrouter) == "OpenCode")
        #expect(ProviderNames.tokens == [.claudeApi, .openaiApi, .geminiApi, .grokApi, .openrouter])
    }
}

extension ProviderTables {
    /// The generated tables with the harness that runs `provider` made up
    /// to answer `canReview`.
    static func madeUp(harnessFor provider: Provider, canReview: Bool) -> ProviderTables {
        let generated = ProviderTables.generated
        return ProviderTables(providers: generated.providers, harnesses: generated.harnesses.map { harness in
            guard harness.acceptedLogins.contains(provider) else { return harness }
            return HarnessDescriptor(
                harness: harness.harness, displayName: "Made-up", runtime: harness.runtime,
                acceptedLogins: harness.acceptedLogins, acceptedTokenWireFamilies: harness.acceptedTokenWireFamilies,
                canReview: canReview, canAct: harness.canAct, canRunCommands: harness.canRunCommands,
                tool: harness.tool)
        })
    }

    /// The generated tables with `provider`'s descriptor made up.
    static func madeUp(provider: Provider, runsWork: Bool, singleLogin: Bool) -> ProviderTables {
        let generated = ProviderTables.generated
        return ProviderTables(providers: generated.providers.map { descriptor in
            guard descriptor.provider == provider else { return descriptor }
            return ProviderDescriptor(
                provider: provider, displayName: descriptor.displayName, runsWork: runsWork,
                singleLogin: singleLogin, api: descriptor.api)
        }, harnesses: generated.harnesses)
    }
}
