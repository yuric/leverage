import Foundation
import LeverageKit
import SwiftUI

/// The Manage agents section of Connect and Change as the owner has it filled
/// in (FR-207, proposed). It is off, and none of its limits has a default: the
/// owner picks the credentials and the providers, and chooses the most agents
/// at once. Agents a seat adds are builders only (ADR 0042 as ruled), so the
/// role is not a choice: the limits always name Builder alone.
struct ManageAgentsDraft: Equatable, Sendable {
    /// The one role a seat may give.
    static let roleChoices: [SeatRole] = [.builder]
    /// The providers an agent that connects on its own may name.
    static let providerChoices: [Provider] = [.claude, .codex, .gemini, .grok]
    static let mostAtOnceChoices = Array(1...10)

    var isOn = false
    var credentialIDs: Set<UUID> = []
    var providers: Set<Provider> = []
    /// Nil until the owner chooses.
    var mostAtOnce: Int?

    init() {}

    /// What a seat has now: on, with its limits.
    init(_ limits: ManageAgents?) {
        guard let limits else { return }
        isOn = true
        credentialIDs = Set(limits.credentialIDs)
        providers = Set(limits.providers)
        mostAtOnce = limits.mostAtOnce
    }

    /// The limits as the request sends them; nil while it is off or any limit
    /// the owner must choose is missing: no number.
    var limits: ManageAgents? {
        guard isOn, let mostAtOnce, Self.mostAtOnceChoices.contains(mostAtOnce) else { return nil }
        return ManageAgents(
            roles: Self.roleChoices,
            credentialIDs: credentialIDs.sorted { $0.uuidString < $1.uuidString },
            providers: Self.providerChoices.filter(providers.contains),
            mostAtOnce: mostAtOnce)
    }

    /// Off needs nothing; on needs every limit chosen.
    var isComplete: Bool { !isOn || limits != nil }

    /// Whether this draft says what `stored` says: the lists as sets.
    func matches(_ stored: ManageAgents?) -> Bool {
        guard let stored else { return !isOn }
        guard isOn, let limits else { return false }
        return Set(limits.roles) == Set(stored.roles) && Set(limits.credentialIDs) == Set(stored.credentialIDs)
            && Set(limits.providers) == Set(stored.providers) && limits.mostAtOnce == stored.mostAtOnce
    }

    /// What Change sends for this draft against what the seat has: nothing
    /// when it is the same, null when turned off, the limits when set or
    /// changed. Nil when the draft is on but incomplete.
    func change(from stored: ManageAgents?) -> Setting<ManageAgents>? {
        if !isComplete { return nil }
        if matches(stored) { return .keep }
        guard let limits else { return .clear }
        return .set(limits)
    }
}

/// The Manage agents section of the Connect and Change sheets. The sheets
/// draw it only when the server's switch is on.
struct ManageAgentsFields: View {
    @Binding var draft: ManageAgentsDraft
    let credentials: [ConnectAgentModel.CredentialChoice]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            FormField(label: AgentsCopy.manageAgentsLabel.text, hint: AgentsCopy.manageAgentsNote.text) {
                Toggle(AgentsCopy.manageAgentsLabel.text, isOn: $draft.isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
            if draft.isOn {
                FormField(label: AgentsCopy.manageRolesLabel.text) {
                    Text(AgentsCopy.manageRolesBuilderOnly.text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                }
                FormField(label: AgentsCopy.manageCredentialsLabel.text) {
                    if credentials.isEmpty {
                        Text(AgentsCopy.manageNoCredentials.text)
                            .font(.system(size: Tokens.FontSize.small))
                            .foregroundStyle(Tokens.Palette.text2)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(credentials) { login in
                                Toggle(login.label, isOn: membership(of: login.id, in: \.credentialIDs))
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                FormField(
                    label: AgentsCopy.manageProvidersLabel.text, hint: AgentsCopy.manageProvidersNote.text
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(ManageAgentsDraft.providerChoices, id: \.self) { provider in
                            Toggle(ProviderNames.name(provider), isOn: membership(of: provider, in: \.providers))
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                FormField(label: AgentsCopy.manageMostLabel.text) {
                    Picker(AgentsCopy.manageMostLabel.text, selection: $draft.mostAtOnce) {
                        Text(AgentsCopy.manageMostChoose.text).tag(Int?.none)
                        ForEach(ManageAgentsDraft.mostAtOnceChoices, id: \.self) { count in
                            Text(verbatim: "\(count)").tag(Int?.some(count))
                        }
                    }
                    .labelsHidden()
                }
                if !draft.isComplete {
                    Text(AgentsCopy.manageChooseNote.text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Tone.wait.foreground)
                }
            }
        }
    }

    private func membership<Value: Hashable>(
        of value: Value, in keyPath: WritableKeyPath<ManageAgentsDraft, Set<Value>>
    ) -> Binding<Bool> {
        Binding(
            get: { draft[keyPath: keyPath].contains(value) },
            set: { isIn in
                if isIn { draft[keyPath: keyPath].insert(value) } else { draft[keyPath: keyPath].remove(value) }
            })
    }
}
