import Foundation

/// The Mac's one reader of the generated provider and harness descriptors
/// (`Provider.descriptor`, `Harness.descriptor`; ADR 0022, PRD FR-062): which
/// harness carries out work on a provider's credentials, and what that
/// harness can do. The app and the helper ask these questions here instead of
/// naming providers. Tests pass made-up descriptors; everything else reads
/// `generated`.
public struct ProviderTables: Sendable {
    public let providers: [ProviderDescriptor]
    public let harnesses: [HarnessDescriptor]

    public init(providers: [ProviderDescriptor], harnesses: [HarnessDescriptor]) {
        self.providers = providers
        self.harnesses = harnesses
    }

    /// The descriptors generated from `api/contract/providers/` and
    /// `api/contract/harnesses/`, in registry order.
    public static let generated = ProviderTables(
        providers: Provider.allCases.map(\.descriptor), harnesses: Harness.allCases.map(\.descriptor))

    public func descriptor(of provider: Provider) -> ProviderDescriptor? {
        providers.first { $0.provider == provider }
    }

    /// The one harness that runs the provider's credentials: for a login,
    /// the harness that accepts it; for a token, the harness whose accepted
    /// wire families meet the provider's `api.wireFamilies` (ADR 0024 item 5).
    /// Nil when none does, or when more than one does, so no run starts on a
    /// guess. The runner, the helper and the app all ask here.
    public func harness(for provider: Provider) -> HarnessDescriptor? {
        let families = Set(descriptor(of: provider)?.api?.wireFamilies?.value ?? [])
        let accepting = harnesses.filter {
            $0.acceptedLogins.contains(provider) || !families.isDisjoint(with: $0.acceptedTokenWireFamilies)
        }
        return accepting.count == 1 ? accepting[0] : nil
    }

    /// Whether a credential of the provider carries out work, so an agent
    /// may be connected to it (FR-071).
    public func runsWork(_ provider: Provider) -> Bool {
        descriptor(of: provider)?.runsWork ?? false
    }

    /// Whether a workspace holds at most one login of the provider: its tool
    /// has one sign-in for the Mac (FR-064).
    public func singleLogin(_ provider: Provider) -> Bool {
        descriptor(of: provider)?.singleLogin ?? false
    }

    /// Whether an agent on the provider's credentials can review: the
    /// provider runs work and its harness's read-only mode answers a review
    /// (FR-063).
    public func canReview(_ provider: Provider) -> Bool {
        runsWork(provider) && harness(for: provider)?.canReview == true
    }

    /// Whether the provider's tool has a sign-in command of its own. Without
    /// one, no window opens and the owner signs in to the tool on the Mac.
    public func hasSignInCommand(_ provider: Provider) -> Bool {
        harness(for: provider)?.tool?.signIn.value.arguments != nil
    }

    /// Whether the provider's sign-in asks the owner for a pasted
    /// authorization code after opening the browser (`reads_from_terminal`).
    public func readsSignInCodeFromTerminal(_ provider: Provider) -> Bool {
        harness(for: provider)?.tool?.signIn.value.readsFromTerminal == .yes
    }

    /// The provider a choice starts on before the owner makes one: the first,
    /// in registry order, whose credentials carry out work.
    public var defaultProvider: Provider {
        providers.first(where: \.runsWork)?.provider ?? Provider.allCases[0]
    }
}
