import SwiftUI

/// Inline paste box for an interactive OAuth sign-in tool (`readsFromTerminal`):
/// shows a masked code input, a Submit button disabled while empty or sending,
/// and any local delivery failure, clearing the field whenever dismissed.
struct SignInCodeEntryView: View {
    @Binding var code: String
    let canSubmit: Bool
    let error: String?
    let onSubmit: () -> Void
    let onDisappearDiscard: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                SecureField(CredentialsCopy.signInCodeLabel.text, text: $code)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        if canSubmit { onSubmit() }
                    }
                Button(CredentialsCopy.submitSignInCode.text, action: onSubmit)
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!canSubmit)
            }
            if let error {
                Text(verbatim: error)
                    .font(.system(size: Tokens.FontSize.small, weight: .medium))
                    .foregroundStyle(Tokens.Tone.stop.foreground)
            }
        }
        .onDisappear(perform: onDisappearDiscard)
    }
}
