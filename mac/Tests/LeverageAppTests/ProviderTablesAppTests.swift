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
        let logins = [claude, codex, gemini].map(ConnectAgentModel.CredentialChoice.init)
        return ChangeAgentModel(api: FakeOwnerAPI(), seat: seat, credentials: logins, onChanged: {}, tables: tables)
    }

    @Test("Connect hides from a Reviewer the logins of a made-up harness that cannot review")
    func connectReviewerFollowsCanReview() async {
        let model = connect(.madeUp(harnessFor: .claude, canReview: false), logins: [claude, codex, gemini])
        await model.load()
        #expect(model.credentials.map(\.provider) == [.claude, .codex, .gemini])
        model.role = .reviewer
        #expect(model.credentials.map(\.provider) == [.codex])
        #expect(model.geminiHiddenForReviewer)
    }

    @Test("Connect offers a Reviewer every login when every harness can review")
    func connectReviewerAllCanReview() async {
        let model = connect(.madeUp(harnessFor: .gemini, canReview: true), logins: [claude, codex, gemini])
        await model.load()
        model.role = .reviewer
        #expect(model.credentials.map(\.provider) == [.claude, .codex, .gemini])
        #expect(!model.geminiHiddenForReviewer)
    }

    @Test("Connect offers only credentials that run work, and starts on the first provider that does")
    func connectFollowsRunsWork() async {
        let model = connect(.madeUp(provider: .claude, runsWork: false, singleLogin: false), logins: [claude, codex])
        #expect(model.provider == .codex)
        await model.load()
        #expect(model.credentials.map(\.provider) == [.codex])
        #expect(connect(.generated, logins: []).provider == .claude)
    }

    @Test("a made-up token that carries out work is offered by Connect and still has no Sign in again")
    func tokenThatRunsWork() async {
        let id = UUID(uuidString: "abababab-7777-4777-8777-abababababab")!
        let token = Fixtures.token(id, name: "Router", provider: .openrouter, state: .signedOut, model: "x-ai/grok-4.7", position: 3)
        let tables = ProviderTables.madeUp(provider: .openrouter, runsWork: true, singleLogin: false)
        let model = connect(tables, logins: [claude, token])
        await model.load()
        #expect(model.credentials.map(\.id) == [Fixtures.loginID, id])
        #expect(await connectedIDs(.tokensOff, logins: [claude, token]) == [Fixtures.loginID])
        let row = CredentialRow(token, now: Date())
        #expect(!row.canSignInAgain)
        #expect(!row.actions.contains(.signInAgain))
    }

    // MARK: a token that runs work (ADR 0024)

    private let tokenID = UUID(uuidString: "cdcdcdcd-8888-4888-8888-cdcdcdcdcdcd")!
    private var workToken: CredentialWithReading { Fixtures.token(tokenID, name: "Work", position: 4) }

    @Test("Connect offers a working token by its provider's name and its model, and fixes the seat's model to the token's")
    func connectOffersToken() async throws {
        let tables = ProviderTables.madeUp(tokensRunWork: [.claudeApi])
        let noModel = Fixtures.token(UUID(), name: "Old", model: nil, position: 5)
        let idle = Fixtures.token(UUID(), name: "Idle", provider: .openrouter, model: "x-ai/grok-4.7", position: 6)
        let owner = Fixtures.owner(credentials: CredentialsList(credentials: [claude, workToken, noModel, idle], asOfSeq: 5))
        owner.script {
            $0.connectSeat = { _, key in .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat) }
        }
        let model = ConnectAgentModel(api: owner, copy: { _ in }, onConnected: {}, tables: tables)
        await model.load()
        #expect(model.credentials.map(\.label) == ["Claude, Personal", "Claude API, Work · claude-sonnet-5-5"])
        #expect(model.credentialLabel == "Login or token")
        model.credentialID = tokenID
        #expect(model.modelChoices.map(\.value) == ["claude-sonnet-5-5"])
        #expect(model.modelName == "claude-sonnet-5-5")
        #expect(model.effortChoices.isEmpty)
        model.mode = .connectsOnItsOwn
        model.mode = .runOnLogin
        #expect(model.modelName == "claude-sonnet-5-5")
        model.name = "Token builder"
        #expect(model.canConnect)
        await model.connect()
        let body = try #require(Fixtures.calls(owner, .connectSeat).first?.body)
        #expect(body["provider"] == .string("claude_api"))
        #expect(body["model"] == .string("claude-sonnet-5-5"))
        #expect(body["credential_id"] == .string(tokenID.contractString))

        let loginsOnly = connect(.tokensOff, logins: [claude, workToken])
        await loginsOnly.load()
        #expect(loginsOnly.credentialLabel == "Login")
    }

    @Test("a Reviewer is offered a working token only when its harness can review")
    func connectReviewerToken() async {
        let model = connect(.madeUp(tokensRunWork: [.claudeApi], canReview: false), logins: [claude, workToken])
        await model.load()
        model.role = .reviewer
        #expect(model.credentials.map(\.id) == [Fixtures.loginID])
        let reviewing = connect(.madeUp(tokensRunWork: [.claudeApi], canReview: true), logins: [claude, workToken])
        await reviewing.load()
        reviewing.role = .reviewer
        #expect(reviewing.credentials.map(\.id) == [Fixtures.loginID, tokenID])
    }

    @Test("Change moves an agent to a working token with the token's model, and a token seat's model picker shows only it")
    func changeToToken() throws {
        let tables = ProviderTables.madeUp(tokensRunWork: [.claudeApi])
        let choices = [claude, workToken].map(ConnectAgentModel.CredentialChoice.init)
        let seat = Fixtures.seat(
            Fixtures.builderID, name: "Claude, Personal", role: .builder, provider: .claude,
            credential: Fixtures.loginID, run: .stopped)
        let model = ChangeAgentModel(api: FakeOwnerAPI(), seat: seat, credentials: choices, onChanged: {}, tables: tables)
        model.credentialID = tokenID
        #expect(model.modelName == "claude-sonnet-5-5")
        #expect(model.modelChoices.map(\.value) == ["claude-sonnet-5-5"])
        #expect(model.effortChoices.isEmpty)
        let request = try #require(model.request)
        #expect(request.credentialID == .set(tokenID))
        #expect(request.model == .set("claude-sonnet-5-5"))

        let onToken = Fixtures.seat(
            Fixtures.builderID, name: "Token", role: .builder, provider: .claudeApi, credential: tokenID, run: .stopped)
        let tokenSeat = ChangeAgentModel(
            api: FakeOwnerAPI(), seat: onToken, credentials: choices, onChanged: {}, tables: tables)
        #expect(tokenSeat.modelChoices.map(\.value) == ["claude-sonnet-5-5"])
    }

    @Test("an agent waits for an account only when no credential below it runs work and is free, a working token included")
    func waitCountsWorkingTokens() {
        let now = Date(timeIntervalSince1970: 1_780_000_600)
        let limited = Fixtures.account(Fixtures.loginID, name: "Personal", since: now, until: now.addingTimeInterval(600), position: 1)
        let seat = Fixtures.seat(
            Fixtures.builderID, name: "Claude, Personal", role: .builder, provider: .claude,
            credential: Fixtures.loginID, run: .running)
        let accounts = [limited.credential, workToken.credential]
        #expect(AgentWait.account(for: seat, in: accounts, at: now, tables: .tokensOff)?.id == Fixtures.loginID)
        #expect(AgentWait.account(for: seat, in: accounts, at: now, tables: .madeUp(tokensRunWork: [.claudeApi])) == nil)
    }

    @Test("setup counts a working token among the credentials agents run on, and starts its agent on the token's model")
    func setupStartsTokenAgent() async {
        let list = CredentialsList(credentials: [claude, workToken], asOfSeq: 3)
        let tables = ProviderTables.madeUp(tokensRunWork: [.claudeApi])
        let made = await AssistantRig.make(credentials: list, choice: .started, tables: tables)
        #expect(made.setup.facts.credentials.map(\.id) == [Fixtures.loginID, tokenID])
        #expect(made.model.agentRows.map(\.credential.offerLabel) == [
            "Claude, Personal", "Claude API, Work · claude-sonnet-5-5",
        ])
        made.owner.script {
            $0.connectSeat = { _, key in .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat) }
        }
        await made.model.startAgents()
        let bodies = Fixtures.calls(made.owner, .connectSeat).compactMap(\.body)
        #expect(bodies.map { $0["model"] } == [.null, .string("claude-sonnet-5-5")])
        #expect(bodies.last?["name"] == .string("Claude API, Work"))

        let generated = await AssistantRig.make(credentials: list, choice: .started, tables: .tokensOff)
        #expect(generated.setup.facts.credentials.map(\.id) == [Fixtures.loginID])
    }

    private func connectedIDs(_ tables: ProviderTables, logins: [CredentialWithReading]) async -> [UUID] {
        let model = connect(tables, logins: logins)
        await model.load()
        return model.credentials.map(\.id)
    }

    @Test("Change hides from a Reviewer the logins of a made-up harness that cannot review")
    func changeReviewerFollowsCanReview() {
        let tables = ProviderTables.madeUp(harnessFor: .codex, canReview: false)
        #expect(change(tables, role: .builder).credentialChoices.map(\.provider) == [.claude, .codex, .gemini])
        let reviewer = change(tables, role: .reviewer)
        #expect(reviewer.credentialChoices.map(\.provider) == [.claude])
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

        let generated = await AssistantRig.make(credentials: list, choice: .started, tables: .tokensOff)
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
    /// to answer `readsFromTerminal` (for `SignInCodeEntryView` tests).
    static func madeUp(harnessFor provider: Provider, readsFromTerminal: Knowledge) -> ProviderTables {
        let generated = ProviderTables.generated
        return ProviderTables(providers: generated.providers, harnesses: generated.harnesses.map { harness in
            guard harness.acceptedLogins.contains(provider), let tool = harness.tool else { return harness }
            let signIn = SignIn(
                arguments: tool.signIn.value.arguments,
                opensBrowserItself: tool.signIn.value.opensBrowserItself,
                readsFromTerminal: readsFromTerminal,
                setEnvironment: tool.signIn.value.setEnvironment,
                urlHosts: tool.signIn.value.urlHosts,
                acpAuthMethods: readsFromTerminal == .yes ? [] : tool.signIn.value.acpAuthMethods)
            let updatedTool = HarnessTool(
                name: tool.name, accountFolderVariable: tool.accountFolderVariable, version: tool.version,
                status: tool.status, signIn: Evidenced(signIn, tool.signIn.evidence), installer: tool.installer,
                environment: tool.environment, extraSearchFolders: tool.extraSearchFolders,
                keyVariable: tool.keyVariable, setEnvironment: tool.setEnvironment)
            return HarnessDescriptor(
                harness: harness.harness, displayName: harness.displayName, runtime: harness.runtime,
                acceptedLogins: harness.acceptedLogins, acceptedTokenWireFamilies: harness.acceptedTokenWireFamilies,
                canReview: harness.canReview, canAct: harness.canAct, canRunCommands: harness.canRunCommands,
                tool: updatedTool)
        })
    }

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

    /// The generated tables with only the token `providers` carrying out
    /// work, on a made-up harness that accepts their wire family and, like
    /// opencode, does not hide the key from the commands it runs (ADR 0024
    /// items 5 and 9). Every other token provider is off, as before the
    /// switch-on (FR-071).
    static func madeUp(tokensRunWork providers: [Provider], canReview: Bool = true) -> ProviderTables {
        let generated = ProviderTables.generated
        let families = Set(providers.flatMap { generated.descriptor(of: $0)?.api?.wireFamilies?.value ?? [] })
        let harness = HarnessDescriptor(
            harness: .codex, displayName: "Made-up harness", runtime: .cliTool, acceptedLogins: [],
            acceptedTokenWireFamilies: Array(families), canReview: canReview, canAct: true, canRunCommands: true,
            tool: nil, keyHiddenFromCommands: Evidenced(false, .documented))
        // The made-up harness is the only one that accepts these wire
        // families, so a token's harness is never ambiguous (ADR 0024 item 5)
        // and the test's canReview is the one read.
        let others = generated.harnesses.filter { Set($0.acceptedTokenWireFamilies).isDisjoint(with: families) }
        return ProviderTables(providers: generated.providers.map { descriptor in
            let on = providers.contains(descriptor.provider)
            guard on || descriptor.provider.kind == .apiToken else { return descriptor }
            return ProviderDescriptor(
                provider: descriptor.provider, displayName: descriptor.displayName, runsWork: on,
                singleLogin: descriptor.singleLogin, api: descriptor.api)
        }, harnesses: others + [harness])
    }

    /// The generated tables as they were before the switch-on pull request
    /// (FR-071): no token provider carries out work.
    static var tokensOff: ProviderTables {
        let generated = ProviderTables.generated
        return ProviderTables(providers: generated.providers.map { descriptor in
            guard descriptor.provider.kind == .apiToken else { return descriptor }
            return ProviderDescriptor(
                provider: descriptor.provider, displayName: descriptor.displayName, runsWork: false,
                singleLogin: descriptor.singleLogin, api: descriptor.api)
        }, harnesses: generated.harnesses)
    }
}
