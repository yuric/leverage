import Foundation
import LeverageKit
import Observation

/// Create the sign-in on a new installation, or sign in (IN-2, MA-5).
///
/// One command at a time. The key of a command that could not be answered
/// (the server was not reached) is kept, so pressing the button again sends
/// the same command and a repeat writes nothing twice; it is dropped when
/// the owner changes what was typed, because the server refuses one key with
/// two bodies. A repeat that is answered without a token (`repeated`) is
/// sent again with a new key, as IN-9 says.
@MainActor
@Observable
final class SignInModel {
    enum Mode: Equatable, Sendable { case create, signIn, hosted, hostedRegistration, checkEmail, localPassword }

    enum State: Equatable, Sendable {
        case idle
        case busy
        case signedIn
        case failed(SignInCopy, retryAfter: Int? = nil)
    }

    private(set) var mode: Mode
    private(set) var state: State = .idle
    private(set) var verificationResent = false
    /// A line that is not this form's own failure, such as a deletion
    /// confirmed while the owner is at Sign in (FR-086, ADR 0041). It changes
    /// neither the mode, the fields nor a submission in progress, and the
    /// next submission, or a failure reported after it, clears it.
    private(set) var notice: SignInCopy?

    var email = "" { didSet { if email != oldValue { forgetKey() } } }
    var password = "" { didSet { if password != oldValue { forgetKey() } } }
    var localPassword = ""

    private enum Backend {
        case local(any OwnerAPI)
        case hosted(signIn: @MainActor (SignInRequest) async throws -> String,
                    adopt: @MainActor (String) async throws -> String, client: HostedSessionClient)
    }

    @ObservationIgnored private let backend: Backend
    @ObservationIgnored private let allowsAccountRequest: @MainActor () async -> Bool
    @ObservationIgnored private let onSignedIn: @MainActor (String) -> Void
    @ObservationIgnored private var pendingKey: IdempotencyKey?

    /// A new password is at least this long (IN-4).
    static let minimumNewPasswordLength = 8

    init(mode: Mode, api: any OwnerAPI, onSignedIn: @escaping @MainActor (String) -> Void) {
        self.mode = mode
        self.backend = .local(api)
        self.allowsAccountRequest = { true }
        self.onSignedIn = onSignedIn
    }

    init(hosted: @escaping @MainActor (SignInRequest) async throws -> String,
         adopt: @escaping @MainActor (String) async throws -> String,
         client: HostedSessionClient, allowsAccountRequest: @escaping @MainActor () async -> Bool,
         onSignedIn: @escaping @MainActor (String) -> Void) {
        self.mode = .hosted
        self.backend = .hosted(signIn: hosted, adopt: adopt, client: client)
        self.allowsAccountRequest = allowsAccountRequest
        self.onSignedIn = onSignedIn
    }

    func reportFailure(_ error: any Error) {
        reportFailure(error, submittingCredentials: false)
    }

    private func reportFailure(_ error: any Error, submittingCredentials: Bool) {
        notice = nil
        if error as? HostedSessionError == .localPasswordRequired {
            let retry = mode == .localPassword
            mode = .localPassword
            password = ""
            localPassword = ""
            state = retry ? .failed(.localPasswordTryAgain) : .idle
        } else if case .localPasswordRateLimited(let retryAfter) = error as? HostedSessionError {
            state = .failed(.localPasswordRateLimited, retryAfter: retryAfter)
        } else {
            if mode == .localPassword, error as? HostedSessionError == .rejected {
                useAnotherAccount()
            }
            state = .failed(failureLine(for: error, submittingCredentials: submittingCredentials))
        }
    }

    /// After Delete account in Settings ends the current session (FR-086).
    func showAccountDeleted() {
        notice = nil
        mode = .hosted
        email = ""
        password = ""
        localPassword = ""
        state = .failed(.accountDeleted)
    }

    /// After Delete account in Settings is confirmed while the owner is
    /// already at Sign in: says so, and keeps what they are doing (ADR 0041).
    /// The notice takes priority over a failure set without `reportFailure`,
    /// such as `showSignOutNotRecorded` from a sign-out still settling; the
    /// next `submit()` clears it.
    func noteAccountDeleted() {
        notice = .accountDeleted
    }

    /// After a Sign out this Mac could not record, and the device API did not acknowledge.
    func showSignOutNotRecorded() {
        state = .failed(.signOutNotRecorded)
    }

    func useAnotherAccount() {
        mode = .hosted
        localPassword = ""
        state = .idle
    }

    func beginRegistration() {
        guard mode == .hosted, !isBusy, state != .signedIn else { return }
        mode = .hostedRegistration
        state = .idle
    }

    func returnToSignIn() {
        guard !isBusy, mode == .hostedRegistration || mode == .checkEmail else { return }
        mode = .hosted
        password = ""
        verificationResent = false
        state = .idle
    }

    func resendVerification() async {
        guard mode == .checkEmail, !isBusy, case .hosted(_, _, let client) = backend else { return }
        verificationResent = false
        state = .busy
        guard await allowsAccountRequest() else { state = .idle; return }
        do {
            try await client.resendVerification(emailAddress: email)
            verificationResent = true
            state = .idle
        } catch {
            reportFailure(error)
        }
    }

    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Whether the button is on.
    var canSubmit: Bool {
        guard state != .busy, state != .signedIn else { return false }
        if mode == .localPassword { return !localPassword.isEmpty }
        if mode == .checkEmail { return false }
        guard trimmedEmail.contains("@"), trimmedEmail.count >= 3, !password.isEmpty else { return false }
        switch mode {
        case .create:
            return password.count >= Self.minimumNewPasswordLength
        case .hostedRegistration:
            return password.unicodeScalars.count >= 12 && password.utf8.count <= 72
        case .signIn, .hosted, .checkEmail, .localPassword:
            return true
        }
    }

    var isBusy: Bool { state == .busy }
    var canRecoverHostedSession: Bool { mode == .hosted && !isBusy }

    /// The line to show under the fields, if any. A notice comes first: it
    /// hides a failure set without `reportFailure` (for example
    /// `showSignOutNotRecorded` during a pending sign-out) until the next
    /// `submit()` clears it.
    var failure: SignInCopy? {
        if let notice { return notice }
        if case .failed(let copy, _) = state { return copy }
        return nil
    }

    var failureText: String? {
        if let notice { return notice.text }
        if case .failed(_, let retryAfter?) = state { return SignInCopy.localPasswordWait(seconds: retryAfter) }
        return failure?.text
    }

    private func forgetKey() { pendingKey = nil }

    /// Sends Create sign-in or Sign in.
    func submit() async {
        guard canSubmit else { return }
        notice = nil
        state = .busy
        if mode == .localPassword, case .hosted(_, let adopt, _) = backend {
            let proof = localPassword
            localPassword = ""
            do {
                let token = try await adopt(proof)
                state = .signedIn
                onSignedIn(token)
            } catch {
                reportFailure(error)
            }
            return
        }
        let request = SignInRequest(emailAddress: trimmedEmail, password: password)
        if mode == .hostedRegistration, case .hosted(_, _, let client) = backend {
            guard await allowsAccountRequest() else { state = .idle; return }
            do {
                try await client.register(request)
                email = request.emailAddress
                password = ""
                mode = .checkEmail
                state = .idle
            } catch {
                reportFailure(error)
            }
            return
        }
        let key = pendingKey ?? IdempotencyKey()
        pendingKey = key
        do {
            if let token = try await send(request, key: key) {
                pendingKey = nil
                state = .signedIn
                onSignedIn(token)
            } else {
                // Answered with no token: sign in again with a new key.
                let fresh = IdempotencyKey()
                pendingKey = fresh
                if let token = try await send(request, key: fresh) {
                    pendingKey = nil
                    state = .signedIn
                    onSignedIn(token)
                } else {
                    state = .failed(.somethingWentWrong)
                }
            }
        } catch {
            reportFailure(error, submittingCredentials: mode == .hosted)
        }
    }

    /// The session token of the answer, or nil for a repeat that carries none.
    private func send(_ request: SignInRequest, key: IdempotencyKey) async throws -> String? {
        let outcome: CommandOutcome<OwnerSessionAnswer>
        switch backend {
        case .hosted(let signIn, _, _): return try await signIn(request)
        case .local(let api):
            outcome = mode == .create
                ? try await api.createOwner(request, key: key)
                : try await api.signIn(request, key: key)
        }
        switch try outcome.completedResult() {
        case .shown(let session): return session.sessionToken
        case .repeated, nil: return nil
        }
    }

    private func failureLine(for error: any Error, submittingCredentials: Bool) -> SignInCopy {
        switch error {
        case let error as TransportError:
            switch error.code {
            case .accountMismatch: return .wrongOwner
            case .serviceUnavailable: return .accountsUnavailable
            case .workspaceLocked: return .onlineRequired
            case .localPasswordRequired: return .localPasswordTryAgain
            case .localPasswordRateLimited: return .localPasswordRateLimited
            case .deviceSessionExpired: return .onlineRequired
            case .unauthenticated: return .wrongDetails
            case .notFound:
                if mode == .create {
                    mode = .signIn
                    return .alreadyCreated
                }
                return .somethingWentWrong
            case .invalid: return .invalidDetails
            case .malformed, .keyReused, .boardReadLimit: return .somethingWentWrong
            }
        case HostedSessionError.onlineRequired: return .onlineRequired
        case HostedSessionError.rejected:
            return submittingCredentials ? .hostedCredentialsRejected : .hostedRejected
        case HostedSessionError.wrongOwner: return .wrongOwner
        case HostedSessionError.rateLimited: return .rateLimited
        case HostedSessionError.unavailable, HostedSessionError.grantRejected: return .accountsUnavailable
        case HostedSessionError.invalidRegistration: return .invalidRegistration
        case HostedSessionError.invalidResponse where mode == .hostedRegistration || mode == .checkEmail:
            return .accountsUnavailable
        case is URLError:
            if case .hosted = backend { return .accountsUnavailable }
            return .cannotReach
        default: return .somethingWentWrong
        }
    }
}
