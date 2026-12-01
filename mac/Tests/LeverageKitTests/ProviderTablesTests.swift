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

    @Test("each login runs on the harness that accepts it; a token on none")
    func harnesses() {
        #expect(logins.map { tables.harness(for: $0)?.harness } == [.claudeCode, .codex, .agy, .grok])
        for provider in tokens { #expect(tables.harness(for: provider) == nil, "\(provider)") }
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
        #expect(Provider.allCases.filter(tables.runsWork) == logins)
        #expect(Provider.allCases.filter(tables.singleLogin) == [.gemini, .grok])
    }

    @Test("a provider can review when its harness can")
    func canReview() {
        #expect(Provider.allCases.filter(tables.canReview) == [.claude, .codex, .grok])
    }

    @Test("only Antigravity has no sign-in command")
    func signInCommand() {
        #expect(logins.filter { !tables.hasSignInCommand($0) } == [.gemini])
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
