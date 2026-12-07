import Foundation
import LeverageKit
import Observation

/// Delete account in Settings (FR-086): says what is deleted and what stays
/// on this Mac, offers Export Workspace first, and deletes only after the
/// current password and an explicit confirmation.
@MainActor
@Observable
final class AccountDeletionModel {
    enum State: Equatable, Sendable {
        case idle, busy, deleted
        /// The refusal's line, and the account service's own text when it
        /// gave one, which the sheet shows instead (FR-086).
        case failed(AccountSettingsCopy, message: String? = nil)
    }

    var password = ""
    var understood = false
    private(set) var state: State = .idle

    @ObservationIgnored private let delete: @MainActor (String) async throws -> Void
    @ObservationIgnored private let export: (@MainActor () async -> Void)?

    /// `export` runs Export Workspace; nil where the app has none to offer.
    init(delete: @escaping @MainActor (String) async throws -> Void, export: (@MainActor () async -> Void)? = nil) {
        self.delete = delete
        self.export = export
    }

    var canExport: Bool { export != nil && state != .busy }
    var canDelete: Bool { !password.isEmpty && understood && state != .busy && state != .deleted }

    var failure: AccountSettingsCopy? {
        if case .failed(let copy, _) = state { copy } else { nil }
    }

    /// What the sheet shows for a refusal: the account service's message,
    /// which says how to reach Stripe's billing portal, else the app's line.
    var failureText: String? {
        if case .failed(let copy, let message) = state { message ?? copy.text } else { nil }
    }

    func exportWorkspace() async {
        guard canExport, let export else { return }
        await export()
    }

    func submit() async {
        guard canDelete else { return }
        let proof = password
        password = ""
        state = .busy
        do {
            try await delete(proof)
            state = .deleted
        } catch {
            state = .failed(Self.line(for: error), message: Self.message(for: error))
        }
    }

    static func line(for error: any Error) -> AccountSettingsCopy {
        switch error {
        case HostedSessionError.passwordRejected: .wrongPassword
        case HostedSessionError.rejected: .signedOut
        case HostedSessionError.rateLimited: .rateLimited
        case HostedSessionError.subscriptionRunning: .subscriptionRunning
        case HostedSessionError.billingUnavailable: .billingUnavailable
        case HostedSessionError.lastAdmin: .lastAdmin
        default: .unconfirmed
        }
    }

    /// The account service's own text for a billing refusal, if it gave one.
    static func message(for error: any Error) -> String? {
        switch error {
        case HostedSessionError.subscriptionRunning(let message), HostedSessionError.billingUnavailable(let message):
            message
        default: nil
        }
    }
}
