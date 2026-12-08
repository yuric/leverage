import LeverageKit
import SwiftUI

/// The Connect sheet (MA-12). Built by the Agents screen, which gives it the
/// way to close itself and to send the owner to Add credential; the shell's
/// `ScreenContext` is in the environment.
struct ConnectAgentSheet: View {
    var binding: SolutionBinding? = nil
    /// The roster read's `board_read_offered` (FR-213); off where no roster
    /// was read, as from Needs you.
    var boardReadOffered = false
    /// The roster read's `agent_actions_enabled` (FR-210); off where no
    /// roster was read.
    var agentActionsEnabled = false
    let connected: @MainActor () -> Void
    let finish: @MainActor () -> Void
    let addLogin: @MainActor () -> Void
    @Environment(ScreenContext.self) private var context
    @State private var box = ScreenModelBox<ConnectAgentModel>()

    var body: some View {
        let model = box.model {
            ConnectAgentModel(
                api: context.owner, copy: { Pasteboard.copySecret($0) }, onConnected: connected,
                preferredLoginID: SetupChecklistHelp.preferredLoginID(context.setup),
                preferredName: SetupChecklistHelp.preferredAgentName(context.setup), binding: binding,
                planCheck: { [subscription = context.subscription] in await subscription.entitlementsForCount() },
                sessionIsCurrent: { [subscription = context.subscription] in subscription.isCurrent },
                agentActionsEnabled: agentActionsEnabled,
                boardReadOffered: boardReadOffered,
                agentManagement: { [management = context.agentManagement] in await management.read() })
        }
        ConnectAgentForm(
            model: model,
            cancel: {
                model.finish()
                finish()
            },
            addLogin: addLogin,
            seePlans: {
                model.finish()
                finish()
                context.navigator.show(.subscription)
            }
        )
        .onDisappear { model.finish() }
    }
}

/// The sheet itself, drawn from its model.
struct ConnectAgentForm: View {
    @Bindable var model: ConnectAgentModel
    let cancel: () -> Void
    let addLogin: () -> Void
    var seePlans: () -> Void = {}
    @State private var loginReadAttempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(AgentsCopy.connectTitle.text)
                .font(.system(size: 20, weight: .semibold))
                .padding(.bottom, 14)
            ScrollView {
                Group {
                    switch model.phase {
                    case .editing, .connecting: fields.disabled(model.isBusy)
                    case .shown:
                        if let prompt = model.prompt {
                            LandingPromptContent(model: prompt)
                        }
                    case .done: connectedOnLogin
                    }
                }
                .padding(.trailing, 6)
            }
            if let line = model.failure, model.phase == .editing || model.phase == .connecting {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: line)
                        .font(.system(size: Tokens.FontSize.body, weight: .medium))
                        .foregroundStyle(Tokens.Tone.stop.foreground)
                    if model.mode == .runOnLogin, case .failed = model.loginRead {
                        Button(ShellCopy.tryAgain.text) { loginReadAttempt += 1 }
                            .buttonStyle(.link)
                    }
                }
                .padding(.top, 8)
            }
            if let line = model.planRefusal, model.phase == .editing {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: line)
                        .font(.system(size: Tokens.FontSize.body, weight: .medium))
                        .foregroundStyle(Tokens.Tone.wait.foreground)
                    Button(SubscriptionCopy.seePlans.text, action: seePlans)
                        .buttonStyle(.link)
                }
                .padding(.top, 8)
            }
            actions.padding(.top, 14)
        }
        .padding(Tokens.Spacing.sheet)
        .frame(width: 480, height: 640)
        .background(Tokens.Palette.sheet)
        .interactiveDismissDisabled(!model.canFinish)
        .task(id: loginReadAttempt) { await model.load() }
    }

    // MARK: the form

    private var fields: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker(AgentsCopy.connectTitle.text, selection: $model.mode) {
                Text(AgentsCopy.modeRunOnLogin.text).tag(ConnectAgentModel.Mode.runOnLogin)
                Text(AgentsCopy.modeOwn.text).tag(ConnectAgentModel.Mode.connectsOnItsOwn)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            if model.mode == .connectsOnItsOwn {
                agentFields
            } else {
                switch model.loginRead {
                case .loading:
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(CredentialsCopy.loading.text)
                case .loaded:
                    if model.needsLogin {
                        addLoginPrompt(AgentsCopy.noLogins.text)
                    } else {
                        agentFields
                    }
                case .failed:
                    EmptyView()
                }
            }
        }
    }

    private var agentFields: some View {
        VStack(alignment: .leading, spacing: 14) {
            FormField(label: AgentsCopy.roleLabel.text) {
                Picker(AgentsCopy.roleLabel.text, selection: $model.role) {
                    ForEach(ConnectAgentModel.roles, id: \.self) { role in
                        Text(AgentsCopy.role(role).text).tag(role)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            if model.mode == .runOnLogin {
                loginField
                if !model.modelChoices.isEmpty {
                    AgentModelPicker(label: AgentsCopy.modelLabel.text, choices: model.modelChoices, selection: $model.modelName)
                }
                if model.offersEffort {
                    AgentModelPicker(label: AgentsCopy.effortLabel.text, choices: model.effortChoices, selection: $model.effort)
                }
            } else {
                FormField(label: AgentsCopy.connectionLabel.text) {
                    Picker(AgentsCopy.connectionLabel.text, selection: $model.connection) {
                        ForEach(LandingPromptConnection.allCases, id: \.self) { connection in
                            Text(AgentsCopy.connection(connection).text).tag(connection)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                FormField(label: AgentsCopy.providerLabel.text, hint: AgentsCopy.promptModelHint.text) {
                    Picker(AgentsCopy.providerLabel.text, selection: $model.provider) {
                        ForEach(ProviderNames.logins, id: \.self) { provider in
                            Text(ProviderNames.name(provider)).tag(provider)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }

            FormField(label: AgentsCopy.nameLabel.text) {
                VStack(alignment: .leading, spacing: 4) {
                    TextField(AgentsCopy.namePlaceholder.text, text: $model.name)
                        .textFieldStyle(.roundedBorder)
                    if let line = model.nameLine {
                        Text(verbatim: line)
                            .font(.system(size: Tokens.FontSize.small, weight: .medium))
                            .foregroundStyle(Tokens.Tone.stop.foreground)
                    }
                }
            }
            AgentStrengthPicker(selection: $model.strengthRank)
            if model.showsNotTestedNote {
                Text(AgentsCopy.notTestedForChecking.text)
                    .font(.system(size: Tokens.FontSize.small, weight: .medium))
                    .foregroundStyle(Tokens.Tone.wait.foreground)
            }
            AgentPermissionsFields(
                permissions: $model.permissions,
                mayAddActions: model.offersAddActions ? $model.mayAddActions : nil)
            if model.boardReadOffered {
                AgentBoardReadFields(boardRead: $model.boardRead, projects: model.boardProjects)
            }
            if model.offersManageAgents {
                ManageAgentsFields(draft: $model.manage, credentials: model.manageCredentials, offersDefaults: true)
            }
        }
    }

    @ViewBuilder
    private var loginField: some View {
        if model.credentials.isEmpty {
            addLoginPrompt(AgentsCopy.geminiHidden.text)
        } else {
            FormField(
                label: model.credentialLabel,
                hint: model.geminiHiddenForReviewer ? AgentsCopy.geminiHidden.text : nil
            ) {
                Picker(model.credentialLabel, selection: $model.credentialID) {
                    ForEach(model.credentials) { login in
                        Text(verbatim: login.label).tag(Optional(login.id))
                    }
                }
                .labelsHidden()
            }
        }
    }

    private func addLoginPrompt(_ sentence: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: sentence)
                .font(.system(size: Tokens.FontSize.body))
                .foregroundStyle(Tokens.Palette.text2)
            Button(AgentsCopy.addLogin.text, action: addLogin)
        }
    }

    // MARK: after connecting

    private var connectedOnLogin: some View {
        Text(verbatim: model.name)
            .font(.system(size: Tokens.FontSize.body, weight: .semibold))
    }

    // MARK: buttons

    private var actions: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 0)
            switch model.phase {
            case .editing, .connecting:
                if model.isBusy {
                    ProgressView().controlSize(.small)
                    Text(AgentsCopy.connecting.text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                }
                Button(AgentsCopy.cancel.text, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(AgentsCopy.connectButton.text) { Task { await model.connect() } }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canConnect)
            case .shown, .done:
                Button(AgentsCopy.done.text, action: cancel)
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canFinish)
            }
        }
    }
}
