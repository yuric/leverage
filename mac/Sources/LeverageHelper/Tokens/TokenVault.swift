import Foundation
import LeverageKit

/// The provider and token received together on the local channel.
struct ProviderToken: Sendable, Equatable, HidesToken {
    let provider: Provider
    let value: String

    var fieldsWithoutToken: [(String, String)] { [("provider", provider.rawValue)] }
}

enum TokenVaultFailure: Error {
    case unboundProvider

    static func checkFailure(for error: any Error) -> HelperCheckFailure {
        error is TokenVaultFailure ? .providerMismatch : .tokenStoreUnavailable
    }
}

/// One saved token's credential ID and the workspace it is marked with;
/// nil when it carries no mark, as a token saved by an earlier version.
struct TokenVaultItem: Sendable, Equatable {
    let credentialID: UUID
    let workspaceID: UUID?
}

/// API tokens indexed by credential ID with their locally chosen provider (TK-1).
/// Each token may carry the workspace it was saved for, which the start-up
/// sweep needs before it deletes one (`StartupCredentialSweep`).
protocol TokenVault: Sendable {
    func store(_ token: ProviderToken, credentialID: UUID) throws
    func read(credentialID: UUID) throws -> ProviderToken?
    func delete(credentialID: UUID) throws
    /// Every saved token's credential ID and mark, never the token.
    func savedItems() throws -> [TokenVaultItem]
    /// Marks the saved token of `credentialID` with the workspace.
    func mark(credentialID: UUID, workspaceID: UUID) throws
    /// Deletes the saved token of `credentialID` only while it is marked with
    /// `workspaceID`.
    func delete(credentialID: UUID, markedWith workspaceID: UUID) throws
}

/// The unbundled and test vault keeps validated tokens for this helper run.
final class MemoryTokenVault: TokenVault, HidesToken, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [UUID: ProviderToken] = [:]
    private var marks: [UUID: UUID] = [:]

    var fieldsWithoutToken: [(String, String)] { [] }

    func store(_ token: ProviderToken, credentialID: UUID) throws {
        lock.withLock { tokens[credentialID] = token }
    }

    func read(credentialID: UUID) throws -> ProviderToken? {
        lock.withLock { tokens[credentialID] }
    }

    func delete(credentialID: UUID) throws {
        lock.withLock {
            tokens[credentialID] = nil
            marks[credentialID] = nil
        }
    }

    func savedItems() throws -> [TokenVaultItem] {
        lock.withLock { tokens.keys.map { TokenVaultItem(credentialID: $0, workspaceID: marks[$0]) } }
    }

    func mark(credentialID: UUID, workspaceID: UUID) throws {
        lock.withLock { if tokens[credentialID] != nil { marks[credentialID] = workspaceID } }
    }

    func delete(credentialID: UUID, markedWith workspaceID: UUID) throws {
        lock.withLock {
            guard marks[credentialID] == workspaceID else { return }
            tokens[credentialID] = nil
            marks[credentialID] = nil
        }
    }

    /// The workspace a saved token is marked with.
    func workspace(of credentialID: UUID) -> UUID? {
        lock.withLock { marks[credentialID] }
    }
}
