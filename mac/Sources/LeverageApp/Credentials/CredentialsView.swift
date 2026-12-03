import LeverageKit
import SwiftUI

/// The Credentials tab. The shell puts its ScreenContext in the environment.
struct CredentialsView: View {
    @Environment(ScreenContext.self) private var context
    private struct Recovery: Identifiable {
        let login: PendingLogin
        let retry: Bool
        var id: UUID { login.id }
    }
    @State private var recovery: Recovery?
    @State private var box = ScreenModelBox<CredentialsModel>()

    var body: some View {
        @Bindable var navigator = context.navigator
        let model = box.model {
            CredentialsModel(
                api: context.owner, noteRead: { [feed = context.feed] in feed.noteRead(asOfSeq: $0) },
                helper: context.runtime.helper)
        }
        CredentialsContent(
            model: model, add: { navigator.presentAddCredential() },
            recover: { login, retry in recovery = Recovery(login: login, retry: retry) },
            overTokenCount: context.subscription.entitlements.overCount(
                .apiTokens, count: model.rows.filter { $0.kind == .apiToken }.count))
            .task {
                model.attach(to: context.feed)
                await model.keepCurrent()
            }
            .onDisappear { model.detach() }
            .setupSheetOpen(navigator.isAddCredentialPresented || recovery != nil)
            .sheet(item: $recovery) { item in
                AddCredentialSheet(pendingLogin: item.login, retryImmediately: item.retry) {
                    recovery = nil
                    Task { await model.load() }
                }.environment(context)
            }
            .sheet(isPresented: $navigator.isAddCredentialPresented) {
                AddCredentialSheet(finish: {
                    navigator.isAddCredentialPresented = false
                    Task { await model.load() }
                })
                .environment(context)
            }
    }
}

struct CredentialsContent: View {
    let model: CredentialsModel
    let add: () -> Void
    var recover: (PendingLogin, Bool) -> Void = { _, _ in }
    /// How many API tokens there are and the plan's count, while the list is over it (FR-194).
    var overTokenCount: PlanOverCount?
    @State private var editingLogin: PendingLogin?
    @State private var renaming: CredentialRow?
    @State private var changingCeiling: CredentialRow?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                note(CredentialsCopy.header.text)
                Spacer(minLength: 0)
                Button(CredentialsCopy.refresh.text) { Task { await model.refresh() } }
                    .disabled(model.isRunningBatch)
                Button(CredentialsCopy.verifyAll.text) { Task { await model.verifyAll() } }
                    .disabled(!model.canVerifyAll)
                Button(CredentialsCopy.addCredential.text, action: add)
                    .buttonStyle(PrimaryButtonStyle())
                    .spotlightAnchor(.addCredential)
            }
            switch model.state {
            case .loading:
                note(CredentialsCopy.loading.text)
            case .signedOut:
                note(ShellCopy.transportUnauthenticated.text, tone: Tokens.Tone.stop.foreground)
            case .failed(let copy):
                note(copy.text, tone: Tokens.Tone.stop.foreground)
            case .loaded:
                EmptyView()
            }
            if let failure = model.actionFailure {
                note(failure, tone: Tokens.Tone.stop.foreground)
            }
            if model.state == .loaded || !model.rows.isEmpty || !model.pendingLogins.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if !model.pendingLogins.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(CredentialsCopy.unfinishedLogins.text).accessibilityAddTraits(.isHeader)
                                ForEach(model.pendingLogins) { login in
                                    HStack {
                                        Text(verbatim: login.name)
                                        Text(verbatim: ProviderNames.name(login.provider))
                                        Text(verbatim: setupState(login.state))
                                        Spacer()
                                        if login.state.ongoing {
                                            Button(CredentialsCopy.resume.text) {
                                                recover(login, false)
                                            }
                                        }
                                        Button(CredentialsCopy.retry.text) {
                                            recover(login, true)
                                        }
                                        Button(CredentialsCopy.editName.text) { editingLogin = login }
                                        Button(CredentialsCopy.remove.text, role: .destructive) { model.askToRemovePendingLogin(login.id) }

                                    }
                                }
                            }
                        }
                        ForEach(model.sections, id: \.kind) { section in
                            credentialSection(section)
                        }
                    }
                }
                .sheet(item: $changingCeiling) { row in
                    SpendCeilingSheet(model: model, row: row)
                }
            }
        }
        .sheet(item: $editingLogin) { login in RenameCredentialSheet(model: model, login: login) }
        .confirmationDialog(
            model.pendingLoginRemoval.map { CredentialsCopy.removeTitle.filled(["name": $0.name]) } ?? "",
            isPresented: Binding(get: { model.pendingLoginRemoval != nil },
                                 set: { if !$0 { model.cancelPendingLoginRemoval() } }),
            titleVisibility: .visible, presenting: model.pendingLoginRemoval
        ) { login in
            Button(CredentialsCopy.remove.text, role: .destructive) { Task { await model.remove(login.id, pending: true) } }
            Button(CredentialsCopy.cancel.text, role: .cancel) { model.cancelPendingLoginRemoval() }
        }
        .sheet(item: $renaming) { row in
            RenameCredentialSheet(model: model, row: row)
        }
        .setupSheetOpen(renaming != nil || changingCeiling != nil || model.pendingRemoval != nil ||
                        editingLogin != nil || model.pendingLoginRemoval != nil)
        .confirmationDialog(
            model.pendingRemoval.map { CredentialsCopy.removeTitle.filled(["name": $0.name]) } ?? "",
            isPresented: removing, titleVisibility: .visible, presenting: model.pendingRemoval
        ) { row in
            Button(CredentialsCopy.remove.text, role: .destructive) {
                Task { await model.remove(row.id) }
            }
            Button(CredentialsCopy.cancel.text, role: .cancel) { model.cancelRemoval() }
        } message: { _ in
            Text(CredentialsCopy.removeMessage.text)
        }
    }

    private func setupState(_ state: PendingLogin.State) -> String {
        switch state {
        case .checking: CredentialsCopy.setupChecking.text
        case .waitingForInstall: CredentialsCopy.setupWaitingForInstall.text
        case .waitingForSignIn: CredentialsCopy.setupWaitingForSignIn.text
        case .failed: CredentialsCopy.setupFailure.text
        case .interrupted: CredentialsCopy.setupInterrupted.text
        }
    }

    private var removing: Binding<Bool> {
        Binding(get: { model.pendingRemoval != nil }, set: { if !$0 { model.cancelRemoval() } })
    }

    private func credentialSection(_ section: CredentialsModel.Section) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text((section.kind == .login ? AddTokenCopy.loginProviders : .tokenProviders).text)
                    .font(.system(size: Tokens.FontSize.body, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if section.kind == .apiToken, let overTokenCount {
                    OverPlanCountNote(feature: .apiTokens, over: overTokenCount)
                }
            }
            if section.groups.isEmpty {
                note((section.kind == .login ? CredentialsCopy.empty : .noTokens).text)
            }
            ForEach(section.groups, id: \.provider) { group in
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: ProviderNames.name(group.provider))
                        .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                        .foregroundStyle(Tokens.Palette.text2)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(group.rows) { row in
                        CredentialRowView(
                            row: row, model: model, rename: { renaming = row }, changeCeiling: { changingCeiling = row })
                    }
                }
            }
        }
    }

    private func note(_ text: String, tone: Color = Tokens.Palette.text2) -> some View {
        Text(verbatim: text)
            .font(.system(size: Tokens.FontSize.body))
            .foregroundStyle(tone)
    }
}
