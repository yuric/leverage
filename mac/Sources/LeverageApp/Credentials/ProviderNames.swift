import LeverageKit

/// The names of the providers and of their tools as the owner reads them,
/// from the generated provider and harness descriptors (FR-062).
enum ProviderNames {
    /// The four providers a login can be added for, in the order the mockup lists them.
    static let logins: [Provider] = ModelCatalog.providers.map(\.provider)

    /// The providers an API token can be added for, in registry order.
    static let tokens: [Provider] = Provider.allCases.filter { $0.kind == .apiToken }

    /// "Claude", "Codex", "Gemini", "Grok", "Claude API" and on.
    static func name(_ provider: Provider) -> String {
        provider.descriptor.displayName
    }

    /// "Claude, Personal": an account as the owner reads it, never by its email or plan.
    static func account(_ credential: Credential) -> String {
        "\(name(credential.provider)), \(credential.name)"
    }

    /// The model the provider's tool names as its default on this Mac, which
    /// Add credential sends (HE-5); nil where the tool names none (Codex and
    /// Antigravity), so the credential keeps no model.
    static func defaultModel(_ provider: Provider) -> String? {
        ProviderCatalog.entry(for: provider.rawValue)?.defaultModel?.value
    }

    /// The tool that runs the provider's agents: "Claude Code", "Codex", "Antigravity", "Grok Build".
    static func tool(_ provider: Provider) -> String {
        ProviderTables.generated.harness(for: provider)?.displayName ?? name(provider)
    }
}
