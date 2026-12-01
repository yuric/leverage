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
    enum Mode: Equatable, Sendable { case create, signIn, hosted, localPassword }

    enum State: Equatable, Sendable {
        case idle
        case busy
        case signedIn
        case failed(SignInCopy, retryAfter: Int? = nil)
    }

    private(set) var mode: Mode
    private(set) var state: State = .idle

    var email = "" { didSet { if email != oldValue { forgetKey() } } }
    var password = "" { didSet { if password != oldValue { forgetKey() } } }
    var localPassword = ""

    private enum Backend {
        case local(any OwnerAPI)
        case hosted(signIn: @MainActor (SignInRequest) async throws -> String,
                    adopt: @MainActor (String) async throws -> String)
    }

    @ObservationIgnored private let backend: Backend
    @ObservationIgnored private let onSignedIn: @MainActor (String) -> Void
    @ObservationIgnored private var pendingKey: IdempotencyKey?

    /// A new password is at least this long (IN-4).
    static let minimumNewPasswordLength = 8

    init(mode: Mode, api: any OwnerAPI, onSignedIn: @escaping @MainActor (String) -> Void) {
        self.mode = mode
        self.backend = .local(api)
        self.onSignedIn = onSignedIn
    }

    init(hosted: @escaping @MainActor (SignInRequest) async throws -> String,
         adopt: @escaping @MainActor (String) async throws -> String,
         onSignedIn: @escaping @MainActor (String) -> Void) {
        self.mode = .hosted
        self.backend = .hosted(signIn: hosted, adopt: adopt)
        self.onSignedIn = onSignedIn
    }

    func reportFailure(_ error: any Error) {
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
            state = .failed(failureLine(for: error))
        }
    }

    /// After Delete account in Settings (FR-086).
    func showAccountDeleted() {
        mode = .hosted
        email = ""
        password = ""
        localPassword = ""
        state = .failed(.accountDeleted)
    }

    func useAnotherAccount() {
        mode = .hosted
        localPassword = ""
        state = .idle
    }

    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Whether the button is on.
    var canSubmit: Bool {
        guard state != .busy, state != .signedIn else { return false }
        if mode == .localPassword { return !localPassword.isEmpty }
        guard trimmedEmail.contains("@"), trimmedEmail.count >= 3, !password.isEmpty else { return false }
        return mode != .create || password.count >= Self.minimumNewPasswordLength
    }

    var isBusy: Bool { state == .busy }

    /// The line to show under the fields, if any.
    var failure: SignInCopy? {
        if case .failed(let copy, _) = state { copy } else { nil }
    }

    var failureText: String? {
        if case .failed(_, let retryAfter?) = state { SignInCopy.localPasswordWait(seconds: retryAfter) } else { failure?.text }
    }

    private func forgetKey() { pendingKey = nil }

    /// Sends Create sign-in or Sign in.
    func submit() async {
        guard canSubmit else { return }
        state = .busy
        if mode == .localPassword, case .hosted(_, let adopt) = backend {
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
        let key = pendingKey ?? IdempotencyKey()
        pendingKey = key
        let request = SignInRequest(emailAddress: trimmedEmail, password: password)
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
            reportFailure(error)
        }
    }

    /// The session token of the answer, or nil for a repeat that carries none.
    private func send(_ request: SignInRequest, key: IdempotencyKey) async throws -> String? {
        let outcome: CommandOutcome<OwnerSessionAnswer>
        switch backend {
        case .hosted(let signIn, _): return try await signIn(request)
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

    private func failureLine(for error: any Error) -> SignInCopy {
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
            case .malformed, .keyReused: return .somethingWentWrong
            }
        case HostedSessionError.onlineRequired: return .onlineRequired
        case HostedSessionError.rejected: return .hostedRejected
        case HostedSessionError.wrongOwner: return .wrongOwner
        case HostedSessionError.rateLimited: return .rateLimited
        case HostedSessionError.unavailable, HostedSessionError.grantRejected: return .accountsUnavailable
        case is URLError where mode == .hosted || mode == .localPassword: return .accountsUnavailable
        case is URLError: return .cannotReach
        default: return .somethingWentWrong
        }
    }
}
