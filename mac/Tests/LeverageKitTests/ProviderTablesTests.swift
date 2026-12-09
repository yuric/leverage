import Foundation
import Testing

@testable import LeverageKit

/// `ProviderTables` answers from the generated descriptors, and from made-up
/// ones when a test passes them (ADR 0022, PRD FR-062, FR-063).
@Suite("Provider tables")
struct ProviderTablesTests {
    private let tables = ProviderTables.generated
    private let logins = Provider.allCases.filter { $0.kind == .login }
    private let tokens = Provider.allCases.filter { $0.kind == .apiToken }

    @Test("the generated tables are every descriptor, in registry order")
    func generated() {
        #expect(tables.providers.map(\.provider) == Provider.allCases)
        #expect(tables.harnesses.map(\.harness) == Harness.allCases)
    }

    @Test("each login runs on the harness that accepts it; a token on opencode, whose commands can read its key")
    func harnesses() {
        #expect(logins.map { tables.harness(for: $0)?.harness } == [.claudeCode, .codex, .agy, .grok])
        for provider in tokens {
            let harness = tables.harness(for: provider)
            #expect(harness?.harness == .opencode, "\(provider)")
            #expect(harness?.acceptedTokenWireFamilies == [.openaiChat], "\(provider)")
            #expect(harness?.tool?.keyVariable?.value == "LEVERAGE_OPENCODE_API_KEY", "\(provider)")
            #expect(harness?.keyHiddenFromCommands?.value == false, "\(provider)")
            // FR-071: each token provider was switched on in its own pull
            // request, once the stand-in end-to-end cases passed; OpenRouter
            // once the owner decided it counts as its own provider (FR-075).
            #expect(tables.runsWork(provider), "\(provider)")
        }
    }

    // The runner and the helper ask this one question (ADR 0022): a provider
    // whose logins two harnesses accept has no harness, so no run starts on
    // a guess.
    @Test("a provider that two harnesses accept runs on neither")
    func twoHarnessesAccept() throws {
        let generated = ProviderTables.generated
        let codex = try #require(generated.harness(for: .codex))
        let both = HarnessDescriptor(
            harness: codex.harness, displayName: codex.displayName, runtime: codex.runtime,
            acceptedLogins: codex.acceptedLogins + [.claude], acceptedTokenWireFamilies: [],
            canReview: codex.canReview, canAct: codex.canAct, canRunCommands: codex.canRunCommands, tool: codex.tool)
        let made = ProviderTables(
            providers: generated.providers, harnesses: generated.harnesses.map { $0.harness == .codex ? both : $0 })
        #expect(made.harness(for: .claude) == nil)
        #expect(made.harness(for: .codex)?.harness == .codex)
    }

    @Test("a provider runs work and is a single login as its descriptor says")
    func providerFacts() {
        for provider in Provider.allCases {
            #expect(tables.runsWork(provider) == provider.descriptor.runsWork, "\(provider)")
            #expect(tables.singleLogin(provider) == provider.descriptor.singleLogin, "\(provider)")
        }
        #expect(Provider.allCases.filter(tables.runsWork) == Provider.allCases)
        #expect(Provider.allCases.filter(tables.singleLogin) == [.gemini, .grok])
    }

    @Test("a provider can review when its harness can")
    func canReview() {
        // opencode can review, so every token provider can (FR-071, FR-075).
        #expect(Provider.allCases.filter(tables.canReview) == [.claude, .codex, .grok] + tokens)
    }

    @Test("every login has a sign-in command and none reads a pasted sign-in code from standard input")
    func signInCommand() {
        #expect(logins.filter { !tables.hasSignInCommand($0) }.isEmpty)
        #expect(logins.filter(tables.readsSignInCodeFromTerminal).isEmpty)

        let terminal = HarnessDescriptor(
            harness: .agy, displayName: "Made-up", runtime: .cliTool, acceptedLogins: [.gemini],
            acceptedTokenWireFamilies: [], canReview: false, canAct: true, canRunCommands: true,
            tool: HarnessTool(
                name: "agy", accountFolderVariable: Evidenced(nil, .help),
                version: Evidenced(["--version"], .probe),
                status: Evidenced(StatusCheck(arguments: nil, reading: .testPrompt), .help),
                signIn: Evidenced(
                    SignIn(arguments: [], opensBrowserItself: .yes, readsFromTerminal: .yes), .probe),
                installer: Evidenced(nil, .documented),
                environment: Evidenced([], .probe),
                extraSearchFolders: Evidenced([], .prd)))
        let custom = ProviderTables(
            providers: tables.providers, harnesses: tables.harnesses.map { $0.harness == .agy ? terminal : $0 })
        #expect(logins.filter(custom.readsSignInCodeFromTerminal) == [.gemini])
    }

    @Test("a choice starts on the first provider that runs work")
    func defaultProvider() {
        #expect(tables.defaultProvider == .claude)
    }

    @Test("a made-up harness that cannot review takes the review away from its login")
    func madeUpHarness() {
        let made = ProviderTables.madeUp(harnessFor: .claude, canReview: false)
        #expect(!made.canReview(.claude))
        #expect(made.canReview(.codex))
        #expect(made.runsWork(.claude))
    }

    // ADR 0024 item 5: a token runs on the one harness whose accepted wire
    // families meet its provider's. No generated harness accepts one yet, so
    // a made-up one proves the path.
    @Test("a token runs on the made-up harness that accepts its provider's wire family")
    func tokenHarness() {
        let made = ProviderTables.madeUp(tokenHarness: .codex, families: [.openaiChat])
        for provider in tokens {
            #expect(made.harness(for: provider)?.acceptedTokenWireFamilies == [.openaiChat], "\(provider)")
            #expect(made.harness(for: provider)?.keyHiddenFromCommands?.value == false, "\(provider)")
        }
        #expect(logins.map { made.harness(for: $0)?.harness } == [.claudeCode, .codex, .agy, .grok])
        #expect(made.harness(for: .codex)?.acceptedLogins == [.codex])
    }

    @Test("a harness of another wire family runs no token")
    func otherFamily() {
        let made = ProviderTables.madeUp(tokenHarness: .codex, families: [.anthropicMessages])
        for provider in tokens { #expect(made.harness(for: provider) == nil, "\(provider)") }
    }

    @Test("a token whose provider names no wire family runs on no harness")
    func noWireFamily() {
        let made = ProviderTables.madeUp(tokenHarness: .codex, families: [.openaiChat])
        let silent = ProviderTables(providers: made.providers.map { descriptor in
            guard descriptor.provider == .openrouter, let api = descriptor.api else { return descriptor }
            return ProviderDescriptor(
                provider: descriptor.provider, displayName: descriptor.displayName, runsWork: descriptor.runsWork,
                singleLogin: descriptor.singleLogin,
                api: ProviderAPI(
                    baseURL: api.baseURL, authentication: api.authentication, validityMethod: api.validityMethod,
                    validityPath: api.validityPath, requestHeaders: api.requestHeaders,
                    responseHeaders: api.responseHeaders, reader: api.reader))
        }, harnesses: made.harnesses)
        #expect(silent.harness(for: .openrouter) == nil)
        #expect(silent.harness(for: .openaiApi) != nil)
    }

    @Test("a token provider that two harnesses would accept runs on neither")
    func twoTokenHarnesses() {
        let one = ProviderTables.madeUp(tokenHarness: .codex, families: [.openaiChat])
        let both = ProviderTables.madeUp(tokenHarness: .grok, families: [.openaiChat], base: one)
        for provider in tokens { #expect(both.harness(for: provider) == nil, "\(provider)") }
    }

    @Test("a token provider made to run work reviews when its harness can")
    func tokenRunsWork() {
        let harness = ProviderTables.madeUp(tokenHarness: .codex, families: [.openaiChat])
        let made = ProviderTables.madeUp(provider: .openrouter, runsWork: true, singleLogin: false, base: harness)
        #expect(made.runsWork(.openrouter))
        #expect(made.canReview(.openrouter))
        let idle = ProviderTables.madeUp(provider: .openaiApi, runsWork: false, singleLogin: false, base: harness)
        #expect(!idle.canReview(.openaiApi))
    }

    @Test("a made-up provider that runs no work can neither review nor be the default")
    func madeUpProvider() {
        let made = ProviderTables.madeUp(provider: .claude, runsWork: false, singleLogin: true)
        #expect(!made.runsWork(.claude))
        #expect(!made.canReview(.claude))
        #expect(made.singleLogin(.claude))
        #expect(made.defaultProvider == .codex)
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
    static func madeUp(
        provider: Provider, runsWork: Bool, singleLogin: Bool, base: ProviderTables = .generated
    ) -> ProviderTables {
        ProviderTables(providers: base.providers.map { descriptor in
            guard descriptor.provider == provider else { return descriptor }
            return ProviderDescriptor(
                provider: provider, displayName: descriptor.displayName, runsWork: runsWork,
                singleLogin: singleLogin, api: descriptor.api)
        }, harnesses: base.harnesses)
    }

    /// The generated tables without the harnesses that run tokens (opencode),
    /// so that a made-up one is the only harness a token could run on.
    static let withoutTokenHarnesses = ProviderTables(
        providers: ProviderTables.generated.providers,
        harnesses: ProviderTables.generated.harnesses.filter(\.acceptedTokenWireFamilies.isEmpty))

    /// `base` with one more harness: a made-up command-line harness, under
    /// `harness`'s name and tool, that accepts no login and runs tokens of
    /// `families` with its key in a made-up variable, which its commands can read.
    static func madeUp(
        tokenHarness harness: Harness, families: [WireFamily], base: ProviderTables = .withoutTokenHarnesses
    ) -> ProviderTables {
        let model = harness.descriptor
        let tool = model.tool.map { tool in
            HarnessTool(
                name: tool.name, accountFolderVariable: Evidenced(nil, .unverified), version: tool.version,
                status: tool.status, signIn: tool.signIn, installer: tool.installer, environment: tool.environment,
                extraSearchFolders: tool.extraSearchFolders, keyVariable: Evidenced("MADE_UP_KEY", .unverified))
        }
        let made = HarnessDescriptor(
            harness: harness, displayName: "Made-up token harness", runtime: .cliTool, acceptedLogins: [],
            acceptedTokenWireFamilies: families, canReview: true, canAct: true, canRunCommands: true, tool: tool,
            keyHiddenFromCommands: Evidenced(false, .unverified))
        return ProviderTables(providers: base.providers, harnesses: base.harnesses + [made])
    }
}
