import Foundation
import LeverageKit
import SwiftUI

/// Create the sign-in on a new installation, or sign in (IN-2, MA-5).
struct SignInView: View {
    @Bindable var model: SignInModel
    @FocusState private var focus: Field?

    private enum Field { case email, password, localPassword }

    private var initialFocus: Field? {
        switch model.mode {
        case .localPassword: .localPassword
        case .checkEmail: nil
        case .create, .signIn, .hosted, .hostedRegistration: .email
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                AppIconView(size: 32)
                Text(title.text)
                    .font(.system(size: 20, weight: .semibold))
            }
            Text(body_.text)
                .font(.system(size: Tokens.FontSize.body))
                .foregroundStyle(Tokens.Palette.text2)

            VStack(alignment: .leading, spacing: 12) {
                if model.mode == .checkEmail {
                    Text(verbatim: model.email)
                        .font(.system(size: Tokens.FontSize.body, weight: .semibold))
                        .textSelection(.enabled)
                    if model.verificationResent {
                        Text(SignInCopy.verificationResent.text)
                            .foregroundStyle(Tokens.Palette.text2)
                    }
                } else if model.mode == .localPassword {
                    field(SignInCopy.localPasswordLabel) {
                        SecureField(SignInCopy.localPasswordLabel.text, text: $model.localPassword)
                            .focused($focus, equals: .localPassword)
                            .onSubmit { submit() }
                    }
                } else {
                    field(SignInCopy.emailLabel) {
                        TextField(SignInCopy.emailPlaceholder.text, text: $model.email)
                            .textContentType(.username)
                            .autocorrectionDisabled()
                            .focused($focus, equals: .email)
                            .onSubmit { focus = .password }
                    }
                    field(SignInCopy.passwordLabel) {
                        SecureField(SignInCopy.passwordLabel.text, text: $model.password)
                            .textContentType(model.mode == .create || model.mode == .hostedRegistration ? .newPassword : .password)
                            .focused($focus, equals: .password)
                            .onSubmit { submit() }
                    }
                }
                if model.mode == .create || model.mode == .hostedRegistration {
                    Text((model.mode == .create ? SignInCopy.passwordHintCreate : .registrationPasswordHint).text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                }
            }
            .disabled(model.mode == .hostedRegistration && model.isBusy)

            if model.mode == .hosted || model.mode == .checkEmail {
                Link(SignInCopy.recover.text, destination: HostedSessionClient.recoveryURL)
            } else if model.mode == .hostedRegistration {
                HStack(spacing: 16) {
                    Link(SignInCopy.privacy.text, destination: URL(string: "https://ageoflever.com/privacy.html")!)
                    Link(SignInCopy.terms.text, destination: URL(string: "https://ageoflever.com/terms.html")!)
                }
            }

            if let failure = model.failureText {
                Text(failure)
                    .font(.system(size: Tokens.FontSize.body, weight: .medium))
                    .foregroundStyle(Tokens.Tone.stop.foreground)
                    .accessibilityAddTraits(.isStaticText)
            }

            HStack(spacing: 10) {
                Button(buttonCopy.text) { submit() }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(model.mode == .checkEmail ? model.isBusy : !model.canSubmit)
                    .keyboardShortcut(.defaultAction)
                if model.mode == .hosted {
                    Button(SignInCopy.signup.text) { model.beginRegistration() }
                        .disabled(model.isBusy)
                } else if model.mode == .hostedRegistration {
                    Button(SignInCopy.signInButton.text) { model.returnToSignIn() }
                        .disabled(model.isBusy)
                } else if model.mode == .checkEmail {
                    Button(SignInCopy.resend.text) { Task { await model.resendVerification() } }
                        .disabled(model.isBusy)
                }
                if model.isBusy {
                    ProgressView().controlSize(.small)
                    Text(SignInCopy.busy.text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                } else if model.mode == .localPassword {
                    Button(SignInCopy.useAnotherAccount.text) { model.useAnotherAccount() }
                }
            }
        }
        .padding(Tokens.Spacing.sheet)
        .frame(width: 400)
        .background(
            Tokens.Palette.sheet, in: RoundedRectangle(cornerRadius: Tokens.Radius.window, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Tokens.Radius.window, style: .continuous)
                .strokeBorder(Tokens.Palette.line, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.2), radius: 24, y: 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            focus = initialFocus
            #if LEVERAGE_PUBLIC_RELEASE
            if model.mode == .hosted {
                Live.appLog(environment: ProcessInfo.processInfo.environment).info("Hosted sign-in screen appeared")
            }
            #endif
        }
        .onChange(of: model.mode) { focus = initialFocus }
    }

    private func submit() {
        if model.mode == .checkEmail {
            model.returnToSignIn()
        } else {
            Task { await model.submit() }
        }
    }

    private var title: SignInCopy {
        switch model.mode {
        case .hosted: .hostedTitle
        case .hostedRegistration: .signup
        case .checkEmail: .checkEmail
        case .localPassword: .localPasswordTitle
        case .create: .createTitle
        case .signIn: .signInTitle
        }
    }
    private var body_: SignInCopy {
        switch model.mode {
        case .hosted: .hostedBody
        case .hostedRegistration: .registrationBody
        case .checkEmail: .checkEmailBody
        case .localPassword: .localPasswordBody
        case .create: .createBody
        case .signIn: .signInBody
        }
    }
    private var buttonCopy: SignInCopy {
        switch model.mode {
        case .create: .createButton
        case .localPassword: .unlock
        case .hostedRegistration: .signup
        case .hosted, .signIn, .checkEmail: .signInButton
        }
    }

    private func field<Content: View>(_ label: SignInCopy, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.text)
                .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                .foregroundStyle(Tokens.Palette.text2)
            content()
                .textFieldStyle(.roundedBorder)
        }
    }
}
