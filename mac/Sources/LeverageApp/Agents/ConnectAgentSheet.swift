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
    /// Existing agent names used to deduplicate auto-generated names without calling `api.seats()`.
    var existingAgentNames: [String] = []
    let connected: @MainActor () -> Void
    let finish: @MainActor () -> Void
    let addLogin: @MainActor () -> Void
    @Environment(ScreenContext.self) private var context
    @State private var box = ScreenModelBox<ConnectAgentModel>()

    var body: some View {
        let model = box.model {
            let checklistLoginID = binding == nil ? SetupChecklistHelp.preferredLoginID(context.setup) : nil
            let checklistAgentName = binding == nil ? SetupChecklistHelp.preferredAgentName(context.setup) : nil
            return ConnectAgentModel(
                api: context.owner, copy: { Pasteboard.copySecret($0) }, onConnected: connected,
                preferredLoginID: checklistLoginID,
                preferredName: checklistAgentName,
                existingAgentNames: existingAgentNames,
                binding: binding,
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

/// Option A 2-Step Connect sheet, drawn from its model.
struct ConnectAgentForm: View {
    @Bindable var model: ConnectAgentModel
    let cancel: () -> Void
    let addLogin: () -> Void
    var seePlans: () -> Void = {}

    @State private var loginReadAttempt = 0
    @State private var showsAdvanced: Bool

    init(
        model: ConnectAgentModel,
        cancel: @escaping () -> Void,
        addLogin: @escaping () -> Void,
        seePlans: @escaping () -> Void = {}
    ) {
        self.model = model
        self.cancel = cancel
        self.addLogin = addLogin
        self.seePlans = seePlans
        _showsAdvanced = State(initialValue: model.hasAdvancedCustomizations || model.nameLine != nil)
    }

    var body: some View {
        CappedVerticalContainer(maxHeight: Tokens.minimumWindowHeight - 40) {
            VStack(alignment: .leading, spacing: 14) {
                header
                ViewThatFits(in: .vertical) {
                    phaseBody
                    ScrollView {
                        phaseBody
                            .padding(.trailing, 4)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                if let line = model.failure, model.phase == .editing || model.phase == .connecting {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: line)
                            .font(.system(size: Tokens.FontSize.body, weight: .medium))
                            .foregroundStyle(Tokens.Tone.stop.foreground)
                        if model.mode == .runOnLogin, case .failed = model.loginRead {
                            Button(ShellCopy.tryAgain.text) { loginReadAttempt += 1 }
                                .buttonStyle(.link)
                        }
                    }
                }
                if let line = model.planRefusal, model.phase == .editing {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: line)
                            .font(.system(size: Tokens.FontSize.body, weight: .medium))
                            .foregroundStyle(Tokens.Tone.wait.foreground)
                        Button(SubscriptionCopy.seePlans.text, action: seePlans)
                            .buttonStyle(.link)
                    }
                }
                Rectangle()
                    .fill(Tokens.Palette.lineSoft)
                    .frame(height: 1)
                actions
            }
            .padding(Tokens.Spacing.sheet)
            .frame(width: 480)
            .background(Tokens.Palette.sheet)
        }
        .interactiveDismissDisabled(!model.canFinish)
        .task(id: loginReadAttempt) {
            if loginReadAttempt > 0 || model.loginRead != .loaded {
                await model.load()
            }
        }
        .onChange(of: model.nameLine) { _, line in
            if line != nil { showsAdvanced = true }
        }
    }

    @ViewBuilder
    private var phaseBody: some View {
        switch model.phase {
        case .editing, .connecting:
            editingBody.disabled(model.isBusy)
        case .shown:
            if let prompt = model.prompt {
                LandingPromptContent(model: prompt)
                    .padding(.trailing, 6)
            }
        case .done:
            connectedOnLogin
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(AgentsCopy.addAgentTitle.text)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Tokens.Palette.text)
            Spacer(minLength: 8)
            if model.phase == .editing || model.phase == .connecting {
                Text((model.mode == .runOnLogin ? AgentsCopy.startsAutomatically : .externalPromptSub).text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Tokens.Palette.muted)
            }
        }
    }

    // MARK: editing body

    private var editingBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.mode == .connectsOnItsOwn {
                stepOneExternal
                stepTwoRole
                advancedSection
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
                        stepOneAccounts
                        stepTwoRole
                        advancedSection
                    }
                case .failed:
                    EmptyView()
                }
            }
        }
    }

    @ViewBuilder
    private var stepOneAccounts: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(AgentsCopy.stepPickAccount.text)
                .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                .foregroundStyle(Tokens.Palette.text2)
            if model.credentials.isEmpty {
                addLoginPrompt(AgentsCopy.geminiHidden.text)
            } else {
                let grid = LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 2),
                    alignment: .leading, spacing: 8
                ) {
                    ForEach(model.credentials) { login in
                        accountTile(login)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(AgentsCopy.stepPickAccount.text)
                if model.credentials.count > 6 {
                    ScrollView {
                        grid.padding(.trailing, 4)
                    }
                    .frame(maxHeight: 196)
                } else {
                    grid
                }
                if model.geminiHiddenForReviewer {
                    Text(AgentsCopy.geminiHidden.text)
                        .font(.system(size: Tokens.FontSize.badge))
                        .foregroundStyle(Tokens.Palette.muted)
                }
            }
        }
    }

    private func accountTile(_ login: ConnectAgentModel.CredentialChoice) -> some View {
        SelectableProviderTile(
            group: login.providerGroup,
            title: login.name,
            subtitle: login.tileSubtitle,
            selected: model.credentialID == login.id,
            accessibilityLabel: login.label
        ) {
            model.credentialID = login.id
        }
    }

    private var stepOneExternal: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(AgentsCopy.stepPickTool.text)
                .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                .foregroundStyle(Tokens.Palette.text2)
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 2),
                alignment: .leading, spacing: 8
            ) {
                ForEach(ProviderNames.logins, id: \.self) { provider in
                    providerTile(provider)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AgentsCopy.stepPickTool.text)
            FormField(label: AgentsCopy.connectionLabel.text, hint: AgentsCopy.promptModelHint.text) {
                Picker(AgentsCopy.connectionLabel.text, selection: $model.connection) {
                    ForEach(LandingPromptConnection.allCases, id: \.self) { connection in
                        Text(AgentsCopy.connection(connection).text).tag(connection)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
    }

    private func providerTile(_ provider: Provider) -> some View {
        let title = ProviderNames.name(provider)
        return SelectableProviderTile(
            group: provider.group,
            title: title,
            subtitle: ProviderNames.tool(provider),
            selected: model.provider == provider,
            accessibilityLabel: title
        ) {
            model.provider = provider
        }
    }

    private var stepTwoRole: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(AgentsCopy.stepPickRole.text)
                .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                .foregroundStyle(Tokens.Palette.text2)
            HStack(alignment: .top, spacing: 8) {
                ForEach([SeatRole.general, .builder, .reviewer], id: \.self) { role in
                    roleCard(role)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AgentsCopy.stepPickRole.text)
            if model.role == .planner || model.role == .orchestrator {
                Text(verbatim: AgentsCopy.customRoleNote(model.role))
                    .font(.system(size: Tokens.FontSize.badge, weight: .medium))
                    .foregroundStyle(Tokens.Tone.info.foreground)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Tokens.Tone.info.background,
                        in: RoundedRectangle(cornerRadius: Tokens.Radius.chip, style: .continuous))
            }
            if model.showsNotTestedNote {
                Text(AgentsCopy.notTestedForChecking.text)
                    .font(.system(size: Tokens.FontSize.small, weight: .medium))
                    .foregroundStyle(Tokens.Tone.wait.foreground)
            }
        }
    }

    private func roleCard(_ role: SeatRole) -> some View {
        let selected = model.role == role
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.control + 1, style: .continuous)
        let title = AgentsCopy.role(role).text
        let desc = AgentsCopy.roleDescription(role)?.text ?? ""
        return Button {
            model.role = role
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title)
                    .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                    .foregroundStyle(Tokens.Palette.text)
                Text(verbatim: desc)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Tokens.Palette.muted)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 54, maxHeight: .infinity, alignment: .topLeading)
            .background(selected ? Tokens.Palette.primary.opacity(0.14) : Tokens.Palette.control, in: shape)
            .overlay(shape.strokeBorder(selected ? Tokens.Palette.primary : Tokens.Palette.line, lineWidth: selected ? 1.5 : 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(desc)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Advanced drawer

    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(Tokens.Palette.lineSoft)
                .frame(height: 1)
                .padding(.bottom, 8)
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { showsAdvanced.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(showsAdvanced ? 90 : 0))
                    Text(AgentsCopy.advancedTitle.text)
                        .font(.system(size: Tokens.FontSize.small, weight: .medium))
                    Spacer(minLength: 8)
                    Text(verbatim: model.advancedSummary)
                        .font(.system(size: 11))
                        .foregroundStyle(Tokens.Palette.placeholder)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(Tokens.Palette.muted)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AgentsCopy.advancedTitle.text)

            if showsAdvanced {
                advancedBody
                    .padding(12)
                    .background(
                        Tokens.Palette.surface,
                        in: RoundedRectangle(cornerRadius: Tokens.Radius.tab, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Tokens.Radius.tab, style: .continuous)
                            .strokeBorder(Tokens.Palette.lineSoft, lineWidth: 1)
                    )
                    .padding(.top, 8)
            }
        }
    }

    private var advancedBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(AgentsCopy.agentNameLabel.text)
                        .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                        .foregroundStyle(Tokens.Palette.text2)
                    Spacer(minLength: 4)
                    Text(AgentsCopy.autoNameHint.text)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Tokens.Palette.muted)
                }
                TextField(model.autoName, text: $model.customName)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(AgentsCopy.agentNameLabel.text)
                if let line = model.nameLine {
                    Text(verbatim: line)
                        .font(.system(size: Tokens.FontSize.small, weight: .medium))
                        .foregroundStyle(Tokens.Tone.stop.foreground)
                }
            }
            FormField(label: AgentsCopy.roleLabel.text) {
                Picker(AgentsCopy.roleLabel.text, selection: $model.role) {
                    ForEach(ConnectAgentModel.roles, id: \.self) { role in
                        Text(AgentsCopy.role(role).text).tag(role)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            Picker(AgentsCopy.connectTitle.text, selection: $model.mode) {
                Text(AgentsCopy.modeRunOnLogin.text).tag(ConnectAgentModel.Mode.runOnLogin)
                Text(AgentsCopy.modeOwn.text).tag(ConnectAgentModel.Mode.connectsOnItsOwn)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if model.mode == .runOnLogin {
                if !model.modelChoices.isEmpty {
                    AgentModelPicker(label: AgentsCopy.modelLabel.text, choices: model.modelChoices, selection: $model.modelName)
                }
                if model.offersEffort {
                    AgentModelPicker(label: AgentsCopy.effortLabel.text, choices: model.effortChoices, selection: $model.effort)
                }
            }
            AgentStrengthPicker(selection: $model.strengthRank)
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

    // MARK: footer actions

    private var actions: some View {
        HStack(spacing: 10) {
            switch model.phase {
            case .editing, .connecting:
                Button {
                    model.mode = model.mode == .runOnLogin ? .connectsOnItsOwn : .runOnLogin
                } label: {
                    Text((model.mode == .runOnLogin ? AgentsCopy.useExternalPrompt : .useLoginInstead).text)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Tokens.Palette.muted)
                        .underline()
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.isBusy)

                Spacer(minLength: 0)
                if model.isBusy {
                    ProgressView().controlSize(.small)
                    Text(AgentsCopy.connecting.text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                }
                Button(AgentsCopy.cancel.text, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(AgentsCopy.addAgentButton.text) { Task { await model.connect() } }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canConnect)
            case .shown, .done:
                Spacer(minLength: 0)
                Button(AgentsCopy.done.text, action: cancel)
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canFinish)
            }
        }
    }
}

private struct SelectableProviderTile: View {
    let group: ProviderGroup
    let title: String
    let subtitle: String
    let selected: Bool
    let accessibilityLabel: String
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.control + 1, style: .continuous)
        Button(action: action) {
            HStack(spacing: 8) {
                ProviderMarkView(group: group, size: .compact)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                        .foregroundStyle(Tokens.Palette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(verbatim: subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Tokens.Palette.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Tokens.Palette.primary.opacity(0.14) : Tokens.Palette.control, in: shape)
            .overlay(shape.strokeBorder(selected ? Tokens.Palette.primary : Tokens.Palette.line, lineWidth: selected ? 1.5 : 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(subtitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Constrains sheet height even when the host proposes an unspecified vertical size (e.g. AppKit `.sheet`).
private struct CappedVerticalContainer: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let constrainedHeight = proposal.height.map { min($0, maxHeight) } ?? maxHeight
        let size = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: constrainedHeight))
        return CGSize(width: size.width, height: min(size.height, constrainedHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let cappedHeight = min(bounds.height, maxHeight)
        child.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: cappedHeight))
    }
}
