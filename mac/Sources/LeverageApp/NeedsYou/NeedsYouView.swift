import AppKit
import SwiftUI

/// The Needs you tab (HM-21): one row for each open item, with its buttons.
/// Built with no arguments; the shell puts its `ScreenContext` in the
/// environment.
struct NeedsYouView: View {
    @Environment(ScreenContext.self) private var context
    var body: some View {
        let model = context.needsYou
        NeedsYouContent(model: model, notificationsAreOff: context.inbox.notificationsAreOff)
            .task {
                model.attach(to: context.feed)
                await model.load()
            }
            .onDisappear { model.detach() }
    }
}

/// What the screen draws from its model.
struct NeedsYouContent: View {
    let model: NeedsYouModel
    let notificationsAreOff: Bool
    @Environment(ScreenContext.self) private var context: ScreenContext?

    private var navigator: Navigator? { context?.navigator }

    private var openedRow: NeedsYouRow? {
        guard let id = navigator?.openInboxID else { return nil }
        return model.rows.first { $0.id == id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let button = notificationSettingsButton {
                VStack(alignment: .leading, spacing: 8) {
                    note(NeedsYouCopy.notificationsOff.text, tone: Tokens.Tone.wait.foreground)
                    button
                }
            }
            switch model.state {
            case .loading: note(NeedsYouCopy.loading.text)
            case .signedOut: note(ShellCopy.transportUnauthenticated.text, tone: Tokens.Tone.stop.foreground)
            case .failed(let copy): note(copy.text, tone: Tokens.Tone.stop.foreground)
            case .loaded: EmptyView()
            }
            if model.state == .loaded, model.rows.isEmpty {
                note(NeedsYouCopy.empty.text)
            }
            if let openedRow {
                Button(CommandMenuCopy.backToNeedsYou.text) { navigator?.closeInboxItem() }
                    .buttonStyle(.link)
                ScrollView {
                    NeedsYouRowView(row: openedRow, model: model)
                }
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(model.rows) { row in
                                NeedsYouRowView(row: row, model: model, isSelected: navigator?.selectedInboxID == row.id)
                                    .id(row.id)
                            }
                        }
                    }
                    .onChange(of: navigator?.selectedInboxID, initial: true) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                }
            }
        }
        .needsYouSolutionSheets(model: model)
        .onChange(of: model.state, initial: true) { _, state in
            if state == .loaded, navigator?.selectedInboxID == nil { navigator?.selectedInboxID = model.rows.first?.id }
        }
        .onChange(of: model.rows.map(\.id)) { _, ids in
            if let id = navigator?.openInboxID, !ids.contains(id) { navigator?.closeInboxItem() }
        }
        .spotlightSheet(item: Binding(get: { model.prompt }, set: { if $0 == nil { model.dismissPrompt() } })) { prompt in
            if let row = model.rows.first(where: { $0.id == prompt.id }) {
                promptView(prompt, row: row)
                    .interactiveDismissDisabled(model.isBusy(row.id))
            }
        }
    }

    var notificationSettingsButton: Button<Text>? {
        guard notificationsAreOff else { return nil }
        return Button(NeedsYouCopy.openSystemSettings.text) { Self.openNotificationSettings() }
    }

    static func openNotificationSettings(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) },
        settingsAppURL: () -> URL? = {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences")
        }
    ) {
        var pane = URLComponents()
        pane.scheme = "x-apple.systempreferences"
        pane.path = "com.apple.Notifications-Settings.extension"
        if let bundleIdentifier {
            pane.queryItems = [URLQueryItem(name: "id", value: bundleIdentifier)]
        }
        if let url = pane.url, openURL(url) { return }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications"), openURL(url) { return }
        if let url = settingsAppURL() { _ = openURL(url) }
    }

    @ViewBuilder
    private func promptView(_ prompt: NeedsYouModel.Prompt, row: NeedsYouRow) -> some View {
        switch prompt.action {
        case .answerDifferently:
            AnswerSheet(model: model, row: row)
        case .returnForRework:
            ReworkSheet(model: model, row: row)
        case .raiseCap:
            AmountSheet(model: model, row: row, title: .raiseCap)
        case .changeBudget:
            AmountSheet(model: model, row: row, title: .changeBudget)
        default:
            EmptyView()
        }
    }

    private func note(_ text: String, tone: Color = Tokens.Palette.text2) -> some View {
        Text(verbatim: text)
            .font(.system(size: Tokens.FontSize.body, weight: .medium))
            .foregroundStyle(tone)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The numbered choices installed by the focused row during this render.
struct DisplayedInboxRow: PreferenceKey {
    static var defaultValue: NeedsYouRow? { nil }

    static func reduce(value: inout NeedsYouRow?, nextValue: () -> NeedsYouRow?) {
        if let focused = nextValue() { value = focused }
    }
}

/// One item: its heading, its sentence and its buttons.
struct NeedsYouRowView: View {
    let row: NeedsYouRow
    @Bindable var model: NeedsYouModel
    var isSelected = false
    @Environment(ScreenContext.self) private var context: ScreenContext?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let chip = row.chip {
                Chip(text: chip, tone: .stop)
            }
            Text(verbatim: row.heading)
                .font(.system(size: Tokens.FontSize.body, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            if let item = row.item, item.revision != nil, row.kind != .agentMentionedYou {
                let needed = item.needed == item.tried ? NeedsYouCopy.needed(for: row.kind) : item.needed
                if let sentence = needed ?? NeedsYouCopy.needed(for: row.kind) { Text(verbatim: sentence) }
                if let title = item.taskTitle { Text(verbatim: title) }
                if let project = item.projectName { Text(verbatim: project) }
                if let agent = item.agentName { Text(verbatim: agent) }
                if let tried = item.tried { detail(NeedsYouCopy.tried.text, tried) }
                if row.taskID != nil {
                    Button(NeedsYouCopy.openTask.text) { Task { await model.openContextTask(row) } }
                        .buttonStyle(.link)
                        .accessibilityLabel(NeedsYouCopy.openTask.text)
                }
            }
            if !row.body.isEmpty && (row.item?.needed == nil || row.solutions.allSatisfy({ $0.choice == .other })) {
                Text(verbatim: row.body)
                    .font(.system(size: Tokens.FontSize.body))
                    .foregroundStyle(Tokens.Palette.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let rule = row.ruleName { detail(NeedsYouCopy.ruleLabel.text, rule) }
            if let reason = row.reason { detail(NeedsYouCopy.reasonLabel.text, reason) }
            if let waiting = model.progressLine(row.id) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(verbatim: waiting)
                            .font(.system(size: Tokens.FontSize.small))
                            .foregroundStyle(Tokens.Palette.text2)
                    }
                    if model.isWaitingForSignInCode(row.id) {
                        SignInCodeEntryView(
                            code: Binding(
                                get: { model.signInCodeInput(for: row.id) },
                                set: { model.setSignInCodeInput($0, for: row.id) }),
                            canSubmit: model.canSubmitSignInCode(row.id),
                            error: model.signInCodeFailure(for: row.id),
                            onSubmit: { Task { await model.submitSignInCode(for: row.id) } },
                            onDisappearDiscard: { model.discardSignInCodeInput(for: row.id) }
                        )
                    }
                }
            } else if model.confirmingCancel == row.id {
                VStack(alignment: .leading, spacing: 8) {
                    Text(NeedsYouCopy.cancelQuestion.text)
                        .font(.system(size: Tokens.FontSize.body, weight: .medium))
                    if row.actionMayHaveStarted {
                        Text(NeedsYouCopy.startedWarning.text)
                            .foregroundStyle(Tokens.Tone.wait.foreground)
                    }
                    HStack(spacing: 8) {
                        Button(NeedsYouCopy.cancelConfirm.text) { Task { await model.confirmCancel() } }
                        Button(NeedsYouCopy.cancelKeep.text) { model.dismissCancel() }
                    }
                }
            } else if model.confirmingRemove == row.id, let question = model.removeQuestion(for: row.id) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: question)
                        .font(.system(size: Tokens.FontSize.body, weight: .medium))
                    Text(CredentialsCopy.removeMessage.text)
                        .foregroundStyle(Tokens.Palette.text2)
                    HStack(spacing: 8) {
                        Button(CredentialsCopy.remove.text, role: .destructive) { Task { await model.confirmRemove() } }
                        Button(NeedsYouCopy.cancelKeep.text) { model.dismissRemove() }
                    }
                }
            } else if model.letThroughRow == row.id {
                VStack(alignment: .leading, spacing: 8) {
                    Text(NeedsYouCopy.letThroughQuestion.text)
                        .font(.system(size: Tokens.FontSize.body, weight: .medium))
                    TextField(NeedsYouCopy.letThroughPlaceholder.text, text: $model.letThroughReason, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...4)
                    HStack(spacing: 8) {
                        Button(NeedsYouCopy.letThroughConfirm.text) { Task { await model.confirmLetThrough() } }
                            .buttonStyle(PrimaryButtonStyle())
                            .disabled(!model.canLetThrough)
                        Button(NeedsYouCopy.goBack.text) { model.dismissLetThrough() }
                    }
                }
            } else if model.confirmingTurnOff == row.id {
                HStack(spacing: 8) {
                    Text(NeedsYouCopy.turnOffQuestion.text)
                        .font(.system(size: Tokens.FontSize.body, weight: .medium))
                    Button(NeedsYouCopy.turnOffConfirm.text) { Task { await model.confirmTurnOff() } }
                    Button(NeedsYouCopy.goBack.text) { model.dismissTurnOff() }
                }
            } else if !row.solutions.isEmpty {
                NeedsYouOptions(row: row, model: model)
            } else if row.item?.revision == nil, !row.buttons.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { buttons }
                    VStack(alignment: .leading, spacing: 8) { buttons }
                }
                .disabled(model.isBusy(row.id))
            }
            if let line = model.failure(for: row.id) {
                Text(verbatim: line)
                    .font(.system(size: Tokens.FontSize.small, weight: .medium))
                    .foregroundStyle(Tokens.Tone.stop.foreground)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Palette.surface, in: RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
                .strokeBorder(isSelected ? Tokens.Palette.primary : Tokens.Palette.line,
                              lineWidth: isSelected ? 2 : 1))
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            if context?.navigator.place == .needsYou { context?.navigator.selectedInboxID = row.id }
        })
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .preference(key: DisplayedInboxRow.self,
                    value: isSelected || context?.navigator.openInboxID == row.id ? row : nil)
    }

    /// "Rule: ..." and "Reason: ...". The reason is text a checker wrote about
    /// the task: it is shown as it came, and is never read as an instruction.
    private func detail(_ label: String, _ value: String) -> some View {
        (Text(verbatim: label + ": ").fontWeight(.medium) + Text(verbatim: value))
            .font(.system(size: Tokens.FontSize.body))
            .foregroundStyle(Tokens.Palette.text2)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private var buttons: some View {
        ForEach(Array(row.buttons.enumerated()), id: \.element.id) { index, button in
            if index == 0 {
                Button(button.label) { run(button) }.buttonStyle(PrimaryButtonStyle())
                    .accessibilityLabel(button.accessibilityLabel ?? button.label)
            } else {
                Button(button.label) { run(button) }
                    .accessibilityLabel(button.accessibilityLabel ?? button.label)
            }
        }
    }

    private func run(_ button: NeedsYouButton) {
        Task { await model.perform(button.action, on: row.id) }
    }
}

struct NeedsYouSheetButtons: View {
    let model: NeedsYouModel
    let row: NeedsYouRow
    let confirm: NeedsYouCopy

    var body: some View {
        if let failure = model.failure(for: row.id) {
            Text(verbatim: failure)
                .foregroundStyle(Tokens.Tone.stop.foreground)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Spacer()
            Button(NeedsYouCopy.closeSheet.text) { model.dismissPrompt() }
                .keyboardShortcut(.cancelAction)
                .disabled(model.isBusy(row.id))
            Button(confirm.text) { Task { await model.confirmPrompt() } }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!model.canConfirmPrompt)
        }
    }
}
