import SwiftUI

/// Settings' Leverage account section, shown while the owner is signed in
/// with a hosted account (FR-086). The account menu's items stay as FR-002 says.
struct AccountSettingsView: View {
    let makeDeletion: @MainActor () -> AccountDeletionModel
    @State private var deletion: AccountDeletionModel?

    var body: some View {
        Form {
            Section(AccountSettingsCopy.heading.text) {
                HStack {
                    Text(AccountSettingsCopy.summary.text)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(AccountSettingsCopy.deleteButton.text, role: .destructive) { deletion = makeDeletion() }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .spotlightSheet(item: $deletion) { model in
            AccountDeletionSheet(model: model) { deletion = nil }
        }
    }
}

extension AccountDeletionModel: Identifiable {}

struct AccountDeletionSheet: View {
    @Bindable var model: AccountDeletionModel
    let close: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(AccountSettingsCopy.sheetTitle.text)
                .font(.title3.weight(.semibold))
            Text(AccountSettingsCopy.whatIsDeleted.text)
            Text(AccountSettingsCopy.whatStays.text)
            Text(AccountSettingsCopy.subscription.text)
            if model.canExport {
                HStack {
                    Text(AccountSettingsCopy.exportOffer.text)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(AccountSettingsCopy.exportButton.text) { Task { await model.exportWorkspace() } }
                }
            }
            SecureField(AccountSettingsCopy.passwordLabel.text, text: $model.password)
                .textContentType(.password)
                .onSubmit { Task { await model.submit() } }
            Toggle(AccountSettingsCopy.understood.text, isOn: $model.understood)
            if let failure = model.failure {
                Text(failure.text)
                    .foregroundStyle(Tokens.Tone.stop.foreground)
            }
            HStack {
                Spacer()
                Button(AccountSettingsCopy.cancel.text, action: close)
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.state == .busy)
                Button(model.state == .busy ? AccountSettingsCopy.busy.text : AccountSettingsCopy.confirm.text,
                       role: .destructive) { Task { await model.submit() } }
                    .disabled(!model.canDelete)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 440)
        .onChange(of: model.state) { _, state in if state == .deleted { close() } }
    }
}
