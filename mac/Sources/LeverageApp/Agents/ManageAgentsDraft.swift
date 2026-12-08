import Foundation
import LeverageKit
import SwiftUI

/// The Manage agents section of Connect and Change as the owner has it filled
/// in (FR-207). It is on by default (decided by the owner, 2026-12-08). In
/// Connect it starts with the server's default limits, which the server works
/// out each time: Builder and General, the logins and tokens the agent may run
/// on itself, any tool when connecting on their own, and 3 at once. The
/// owner can choose limits of their own instead, or turn it off. Change shows
/// what the seat has now, its default limits included, as limits to keep,
/// change or turn off.
struct ManageAgentsDraft: Equatable, Sendable {
    /// The roles a seat may give. Whatever its role, an agent a seat adds
    /// only builds.
    static let roleChoices: [SeatRole] = [.builder, .general]
    /// The providers an agent that connects on its own may name.
    static let providerChoices: [Provider] = [.claude, .codex, .gemini, .grok]
    static let mostAtOnceChoices = Array(1...10)
    /// The default limits' most agents at once.
    static let defaultMostAtOnce = 3

    var isOn = true
    /// In Connect: the server's default limits, sent as no value at all.
    var usesDefaults = true
    var roles: Set<SeatRole> = Set(Self.roleChoices)
    var credentialIDs: Set<UUID> = []
    var providers: Set<Provider> = []
    /// Nil until the owner chooses.
    var mostAtOnce: Int? = Self.defaultMostAtOnce

    /// Connect's draft: on, with the default limits.
    init() {}

    /// What a seat has now: on with its limits, or off. When
    /// `validCredentialIDs` is given, any removed credential ID is dropped so
    /// it is never sent back on save.
    init(_ limits: ManageAgents?, validCredentialIDs: Set<UUID>? = nil) {
        usesDefaults = false
        guard let limits else {
            isOn = false
            return
        }
        roles = Set(limits.roles)
        let loaded = Set(limits.credentialIDs)
        credentialIDs = validCredentialIDs.map { loaded.intersection($0) } ?? loaded
        providers = Set(limits.providers)
        mostAtOnce = limits.mostAtOnce
    }

    /// The owner's own limits as the request sends them; nil while it is off,
    /// on the default limits, or any limit the owner must choose is missing:
    /// no role or no number.
    var limits: ManageAgents? {
        guard isOn, !usesDefaults, !roles.isEmpty, let mostAtOnce,
              Self.mostAtOnceChoices.contains(mostAtOnce) else { return nil }
        return ManageAgents(
            roles: Self.roleChoices.filter(roles.contains),
            credentialIDs: credentialIDs.sorted { $0.uuidString < $1.uuidString },
            providers: Self.providerChoices.filter(providers.contains),
            mostAtOnce: mostAtOnce)
    }

    /// Off and the default limits need nothing; limits of the owner's own
    /// need a role and a number.
    var isComplete: Bool { !isOn || usesDefaults || limits != nil }

    /// What Connect sends: nothing for the default limits, null for off, the
    /// owner's limits when chosen. Nil when they are incomplete.
    var connectSetting: Setting<ManageAgents>? {
        guard isComplete else { return nil }
        guard isOn else { return .clear }
        guard let limits else { return .keep }
        return .set(limits)
    }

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
/// draw it unless the server's kill switch is off.
struct ManageAgentsFields: View {
    @Binding var draft: ManageAgentsDraft
    let credentials: [ConnectAgentModel.CredentialChoice]
    /// Connect offers the default limits; Change shows the seat's limits.
    var offersDefaults = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            FormField(label: AgentsCopy.manageAgentsLabel.text, hint: AgentsCopy.manageAgentsNote.text) {
                Toggle(AgentsCopy.manageAgentsLabel.text, isOn: $draft.isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
            if draft.isOn && offersDefaults {
                FormField(label: AgentsCopy.manageLimitsLabel.text) {
                    Picker(AgentsCopy.manageLimitsLabel.text, selection: $draft.usesDefaults) {
                        Text(AgentsCopy.manageLimitsDefault.text).tag(true)
                        Text(AgentsCopy.manageLimitsChoose.text).tag(false)
                    }
                    .labelsHidden()
                    .pickerStyle(.radioGroup)
                }
                if draft.usesDefaults {
                    Text(AgentsCopy.manageDefaultsNote.text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                }
            }
            if draft.isOn && !(offersDefaults && draft.usesDefaults) {
                FormField(label: AgentsCopy.manageRolesLabel.text, hint: AgentsCopy.manageRolesNote.text) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(ManageAgentsDraft.roleChoices, id: \.self) { role in
                            Toggle(AgentsCopy.role(role).text, isOn: membership(of: role, in: \.roles))
                        }
                    }
                    .toggleStyle(.checkbox)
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
                    Text((draft.roles.isEmpty ? AgentsCopy.manageChooseRoleNote : AgentsCopy.manageChooseNote).text)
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
