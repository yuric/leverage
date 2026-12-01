import SwiftUI

/// Change spend ceiling, from a working token's row (FR-077, ADR 0024
/// item 17): one amount in US dollars, sent as `set_spend_ceiling`.
struct SpendCeilingSheet: View {
    let model: CredentialsModel
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var amount: String
    @State private var failure: String?
    @State private var isSaving = false

    init(model: CredentialsModel, row: CredentialRow) {
        self.model = model
        id = row.id
        _amount = State(initialValue: model.ceilingFieldText(row))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(CredentialsCopy.changeCeiling.text)
                .font(.system(size: Tokens.FontSize.head, weight: .semibold))
            FormField(label: AddTokenCopy.ceilingLabel.text, hint: AddTokenCopy.ceilingHint.text) {
                TextField(AddTokenCopy.ceilingLabel.text, text: $amount)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isSaving)
                    .onChange(of: amount) { failure = nil }
            }
            if let failure {
                Text(verbatim: failure)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Tone.stop.foreground)
            }
            HStack {
                Spacer()
                Button(CredentialsCopy.cancel.text) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                Button((isSaving ? CredentialsCopy.savingCeiling : .saveCeiling).text) {
                    isSaving = true
                    Task {
                        let error = await model.setCeiling(id, to: amount)
                        isSaving = false
                        if let error { failure = error } else { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving || amount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
        .interactiveDismissDisabled(isSaving)
    }
}
