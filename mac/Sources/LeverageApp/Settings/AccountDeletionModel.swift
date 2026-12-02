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
        case failed(AccountSettingsCopy)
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
        if case .failed(let copy) = state { copy } else { nil }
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
            state = .failed(Self.line(for: error))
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
}
