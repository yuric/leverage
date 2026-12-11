import AppKit
import LeverageKit
import SwiftUI

/// The Add credential pop-up (MA-17). Built by the Credentials screen, which
/// gives it the way to close itself; the shell's `ScreenContext` is in the
/// environment. `finish` runs when the credential was added and when the owner
/// cancels.
struct AddCredentialSheet: View {
    var pendingLogin: PendingLogin? = nil
    var retryImmediately = false
    let finish: @MainActor () -> Void
    @Environment(ScreenContext.self) private var context
    @State private var box = ScreenModelBox<AddCredentialModel>()

    var body: some View {
        let model = box.model {
            AddCredentialModel(
                api: context.owner, onAdded: finish, helper: context.runtime.helper,
                planCheck: { [subscription = context.subscription] in await subscription.entitlementsForCount() },
                sessionIsCurrent: { [subscription = context.subscription] in subscription.isCurrent },
                tokenAdds: context.tokenAdds)
        }
        AddCredentialForm(
            model: model,
            cancel: {
                model.cancel()
                finish()
            },
            providerHint: SetupChecklistHelp.addCredentialHint(context.setup),
            seePlans: {
                model.cancel()
                finish()
                context.navigator.show(.subscription)
            }
        )
        .task {
            await model.load()
            guard !Task.isCancelled else { return }
            if let pendingLogin { await model.resume(pendingLogin, retryImmediately: retryImmediately) }
        }
        .onDisappear { model.cancel() }
    }
}

/// The pop-up itself, drawn from its model.
struct AddCredentialForm: View {
    @Bindable var model: AddCredentialModel
    let cancel: () -> Void
    /// Setup's line above the providers, asking for a different provider; nil without setup.
    var providerHint: String?
    /// Closes the pop-up and opens the Subscription page (FR-193).
    var seePlans: () -> Void = {}
    /// Where Copy command writes: the general pasteboard, or a board of a test's own.
    var pasteboard: NSPasteboard = .general

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(CredentialsCopy.sheetTitle.text)
                .font(.system(size: 20, weight: .semibold))
            switch model.step {
            case .pickProvider: pickStep
            case .nameIt: nameStep
            case .checking, .done: checkStep
            }
            if let line = model.planRefusal {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: line)
                        .font(.system(size: Tokens.FontSize.small, weight: .medium))
                        .foregroundStyle(Tokens.Tone.wait.foreground)
                    Button(SubscriptionCopy.seePlans.text, action: seePlans)
                        .buttonStyle(.link)
                }
            }
            Spacer(minLength: 0)
            actions
        }
        .padding(Tokens.Spacing.sheet)
        .frame(width: 440, height: 520)
        .background(Tokens.Palette.sheet)
    }

    // MARK: step 1

    private var pickStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            label(CredentialsCopy.stepPick.text)
            if let providerHint {
                Text(verbatim: providerHint)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Tone.info.foreground)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        Tokens.Tone.info.background,
                        in: RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    label(AddTokenCopy.loginProviders.text)
                    providerButtons(for: .login)
                    label(AddTokenCopy.tokenProviders.text)
                    providerButtons(for: .apiToken)
                }
                .padding(.horizontal, 2)
            }
            if let line = model.failure {
                problem(line)
                if let detail = model.failureDetail {
                    FailureDetailsDisclosure(detail: detail)
                }
            }
        }
    }

    private func providerButtons(for kind: CredentialKind) -> some View {
        ForEach(model.providers.filter { $0.kind == kind }) { choice in
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    model.pick(choice.provider)
                } label: {
                    HStack {
                        Text(verbatim: choice.name)
                        Spacer(minLength: 0)
                        if choice.isAdded {
                            Text(CredentialsCopy.added.text)
                                .foregroundStyle(Tokens.Palette.text2)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 28)
                }
                .disabled(choice.isAdded)
                if let note = choice.addedNote {
                    Text(verbatim: note)
                        .font(.caption)
                        .foregroundStyle(Tokens.Palette.text2)
                }
            }
        }
    }

    // MARK: step 2

    private var nameStep: some View {
        let provider = model.selection?.name ?? ""
        return VStack(alignment: .leading, spacing: 8) {
            label(model.isToken ? AddTokenCopy.stepName.text : CredentialsCopy.stepName.text)
            FormField(
                label: model.isToken ? AddTokenCopy.nameLabel.filled(["provider": provider])
                    : CredentialsCopy.nameLabel.filled(["provider": provider]),
                hint: model.isToken ? nil : CredentialsCopy.nameHint.filled(["provider": provider])
            ) {
                TextField(CredentialsCopy.namePlaceholder.text, text: $model.name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        Task {
                            if model.isToken { await model.addToken() } else { await model.signIn() }
                        }
                    }
            }
            if let line = model.nameLine {
                problem(line)
            }
            if let hint = model.additionalLoginHint {
                aside(hint)
            }
            if model.isToken {
                FormField(label: AddTokenCopy.tokenLabel.text) {
                    SecureField(AddTokenCopy.tokenLabel.text, text: $model.token)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await model.addToken() } }
                }
            }
            if model.offersTokenModel {
                FormField(label: AddTokenCopy.modelLabel.text) {
                    Picker(AddTokenCopy.modelLabel.text, selection: $model.tokenModel) {
                        ForEach(model.tokenModels) { choice in
                            Text(verbatim: choice.label).tag(choice.id)
                        }
                    }
                    .labelsHidden()
                }
                FormField(label: AddTokenCopy.ceilingLabel.text, hint: AddTokenCopy.ceilingHint.text) {
                    TextField(AddTokenCopy.ceilingLabel.text, text: $model.ceiling)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await model.addToken() } }
                }
                if let line = model.ceilingLine {
                    problem(line)
                }
            }
        }
    }

    // MARK: the checks

    private var checkStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(model.checks) { line in
                    HStack(spacing: 8) {
                        CheckMark(state: line.state)
                        Text(verbatim: line.text)
                            .font(.system(size: Tokens.FontSize.body))
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(Text(verbatim: stateWord(line.state)))
                }
                if let note = model.signInNote {
                    aside(note)
                    if let hint = model.additionalLoginHint {
                        aside(hint)
                    }
                }
                if model.showsSignInCodeInput {
                    SignInCodeEntryView(
                        code: $model.signInCodeInput,
                        canSubmit: model.canSubmitSignInCode,
                        error: model.signInCodeFailure,
                        onSubmit: { Task { await model.submitSignInCode() } },
                        onDisappearDiscard: { model.discardSignInCodeInput() }
                    )
                }
                if let ask = model.installAsk {
                    VStack(alignment: .leading, spacing: 8) {
                        aside(ask.text)
                        CredentialInstallActions(model: model, ask: ask, pasteboard: pasteboard) {
                            Task { await model.install() }
                        }
                        if let line = model.installFailure {
                            problem(line)
                        }
                    }
                }
                if let line = model.failure {
                    problem(line)
                    if let detail = model.failureDetail {
                        FailureDetailsDisclosure(detail: detail)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 2)
        }
    }

    // MARK: buttons

    private var actions: some View {
        HStack(spacing: 10) {
            if model.step == .nameIt {
                Button(CredentialsCopy.back.text) { model.back() }
            }
            Spacer(minLength: 0)
            Button(CredentialsCopy.cancel.text, action: cancel)
                .keyboardShortcut(.cancelAction)
            switch model.step {
            case .nameIt:
                if model.isToken {
                    Button(AddTokenCopy.add.text) { Task { await model.addToken() } }
                        .buttonStyle(PrimaryButtonStyle())
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.canAddToken)
                } else {
                    Button(CredentialsCopy.signIn.text) { Task { await model.signIn() } }
                        .buttonStyle(PrimaryButtonStyle())
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.canSignIn)
                }
            case .checking where model.canRetry:
                if model.canResumeLogin {
                    Button(CredentialsCopy.resume.text) { Task { await model.signIn() } }
                        .buttonStyle(PrimaryButtonStyle())
                        .keyboardShortcut(.defaultAction)
                }
                if model.isWorking || model.canResumeLogin {
                    Button(CredentialsCopy.retry.text) { Task { await model.retry() } }
                } else {
                    Button(CredentialsCopy.retry.text) { Task { await model.retry() } }
                        .buttonStyle(PrimaryButtonStyle())
                        .keyboardShortcut(.defaultAction)
                }
            case .pickProvider, .checking, .done:
                EmptyView()
            }
        }
    }

    // MARK: small parts

    private func label(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: Tokens.FontSize.small, weight: .semibold))
            .foregroundStyle(Tokens.Palette.text2)
    }

    private func aside(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: Tokens.FontSize.small))
            .foregroundStyle(Tokens.Palette.text2)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous))
    }

    private func problem(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: Tokens.FontSize.body, weight: .medium))
            .foregroundStyle(Tokens.Tone.stop.foreground)
    }

    private func stateWord(_ state: HelperCheckState) -> String {
        switch state {
        case .waiting: CredentialsCopy.stateWaiting.text
        case .running, .waitingForSignIn, .waitingForInstall: CredentialsCopy.stateWorking.text
        case .passed: CredentialsCopy.statePassed.text
        case .failed: CredentialsCopy.stateFailed.text
        }
    }
}

/// Collapsed-by-default disclosure showing bounded, redacted error details
/// when a post-sign-in credential check (`test_prompt` or `token_works`) fails.
struct FailureDetailsDisclosure: View {
    let detail: String
    @State private var isExpanded: Bool

    init(detail: String, expanded: Bool = false) {
        self.detail = detail
        _isExpanded = State(initialValue: expanded)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ScrollView {
                Text(verbatim: detail)
                    .font(.system(size: Tokens.FontSize.small, design: .monospaced))
                    .foregroundStyle(Tokens.Palette.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 130)
            .background(
                Tokens.Palette.inset,
                in: RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous))
            .padding(.top, 4)
        } label: {
            Text(CredentialsCopy.errorDetails.text)
                .font(.system(size: Tokens.FontSize.small, weight: .medium))
                .foregroundStyle(Tokens.Palette.text2)
                .contentShape(Rectangle())
                .onTapGesture { isExpanded.toggle() }
        }
    }
}

/// A tick, a spinner, a cross or an empty circle for one check.
struct CheckMark: View {
    let state: HelperCheckState

    var body: some View {
        Group {
            switch state {
            case .passed:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Tokens.Palette.ok)
            case .failed:
                Image(systemName: "xmark.circle.fill").foregroundStyle(Tokens.Tone.stop.foreground)
            case .running, .waitingForSignIn, .waitingForInstall:
                ProgressView().controlSize(.small)
            case .waiting:
                Image(systemName: "circle").foregroundStyle(Tokens.Palette.field)
            }
        }
        .frame(width: 18, height: 18)
        .accessibilityHidden(true)
    }
}


/// The same installer and clipboard actions in Add Credential and setup.
struct CredentialInstallActions: View {
    let model: AddCredentialModel
    let ask: AddCredentialModel.InstallAsk
    var pasteboard: NSPasteboard = .general
    let install: () -> Void
    @State private var copied = false
    @State private var copyCount = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let manual = ask.manual {
                Text(verbatim: manual.instructions)
                    .font(.system(size: Tokens.FontSize.small))
                if model.isWorking {
                    Text(CredentialsCopy.manualContinues.text)
                        .font(.system(size: Tokens.FontSize.small))
                } else if model.canRetry {
                    Text(CredentialsCopy.manualRecheck.text)
                        .font(.system(size: Tokens.FontSize.small))
                }
                Text(verbatim: manual.text)
                    .font(.system(size: Tokens.FontSize.small, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if ask.canInstall {
                    if let installing = model.installNote {
                        ProgressView().controlSize(.small)
                        Text(verbatim: installing)
                            .font(.system(size: Tokens.FontSize.small))
                    } else {
                        Button(model.installButton.text, action: install)
                    }
                }
                if let manual = ask.manual {
                    Button(manual.copyLabel.text) {
                        copied = manual.copy(to: pasteboard)
                        guard copied else { return }
                        copyCount += 1
                        AccessibilityNotification.Announcement(CredentialsCopy.installCopied.text).post()
                    }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .help(CredentialsCopy.copyShortcut.text)
                    if copied {
                        Text(CredentialsCopy.installCopied.text)
                            .font(.system(size: Tokens.FontSize.small))
                    }
                }
            }
        }
        .task(id: copyCount) {
            guard copyCount > 0 else { return }
            do {
                try await Task.sleep(for: .seconds(2))
                copied = false
            } catch {
                // A new copy restarts the confirmation, or the panel closed.
            }
        }
    }
}
