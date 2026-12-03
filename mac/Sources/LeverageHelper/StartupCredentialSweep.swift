import Foundation
import LeverageKit

/// At start-up, before the request loop's first look, deletes the local
/// credentials of this workspace the server does not list: a saved token
/// in the vault, and an account folder under `<support folder>/accounts/`.
/// They are what a Remove or a rolled-back Add left when the helper could
/// not delete them then (the owner's answer of 2026-12-03, "Yes, with
/// guards").
///
/// Guards, each of which keeps everything it does not pass:
/// - The server's `list_helper_credentials` answered within `limit`. A
///   failed or late read deletes nothing and leaves the workspace unknown.
/// - Absence alone needs at least one listed credential. When the last
///   login was discarded, its explicit id authorizes cleaning that folder.
/// - The token or folder is marked with the workspace the server answered
///   for. One with no mark, as saved before marks, or with another
///   workspace's mark, as a second installation on this Mac shares the
///   Keychain, is never deleted.
/// - A folder is deleted only through `AccountFolderRemoval`, which
///   follows no link and needs the helper's ownership record.
///
/// A token or folder the server lists and that has no mark is marked with
/// the workspace, so that a later sweep can delete it once it is removed.
/// Only this helper's requests save a token or make a folder, and the loop
/// has not started, so nothing is saved between the read and a delete.
struct StartupCredentialSweep: Sendable {
    let api: any HelperAPI
    let cleanup: CredentialCleanup
    let limit: Duration
    let log: Log

    enum KeptReason: Equatable, Sendable {
        case readFailed
        case serverListsNone
    }

    enum Outcome: Equatable, Sendable {
        case keptAll(KeptReason)
        case swept(deletedTokens: [UUID], deletedFolders: [UUID])
    }

    func run() async -> Outcome {
        guard let list = await read() else {
            log.warning("kept every local credential: the server's list of credentials could not be read")
            return .keptAll(.readFailed)
        }
        cleanup.workspace.set(list.workspaceID)
        let listed = Set(list.credentialIDs)
        let discarded = Set(list.discardedLoginIDs ?? []).subtracting(listed)
        guard !listed.isEmpty || !discarded.isEmpty else {
            log.info("kept every local credential: the server lists none")
            return .keptAll(.serverListsNone)
        }
        let tokens = listed.isEmpty ? [] : sweepTokens(listed: listed, workspaceID: list.workspaceID)
        let folders = sweepFolders(listed: listed, discarded: discarded, workspaceID: list.workspaceID)
        if !tokens.isEmpty || !folders.isEmpty {
            log.info("deleted \(tokens.count) saved token(s) and \(folders.count) settings folder(s) the server does not list")
        }
        return .swept(deletedTokens: tokens, deletedFolders: folders)
    }

    /// The server's answer, or nil when it failed or did not come in time.
    private func read() async -> HelperCredentialList? {
        await withTaskGroup(of: HelperCredentialList?.self) { group in
            group.addTask { [api] in try? await api.listCredentials() }
            group.addTask { [limit] in
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func sweepTokens(listed: Set<UUID>, workspaceID: UUID) -> [UUID] {
        let items: [TokenVaultItem]
        do {
            items = try cleanup.vault.savedItems()
        } catch {
            log.warning("kept every saved token: the saved tokens could not be listed")
            return []
        }
        var deleted: [UUID] = []
        for item in items {
            let id = item.credentialID
            if listed.contains(id) {
                guard item.workspaceID == nil else { continue }
                do {
                    try cleanup.vault.mark(credentialID: id, workspaceID: workspaceID)
                } catch {
                    log.warning("could not mark the saved token of credential \(id.contractString) with its workspace")
                }
            } else if item.workspaceID == workspaceID {
                do {
                    try cleanup.vault.delete(credentialID: id, markedWith: workspaceID)
                    deleted.append(id)
                    log.info("deleted the saved token of credential \(id.contractString): the server does not list it")
                } catch {
                    log.warning("could not delete the saved token of credential \(id.contractString)")
                }
            }
        }
        return deleted.sorted { $0.uuidString < $1.uuidString }
    }

    private func sweepFolders(listed: Set<UUID>, discarded: Set<UUID>, workspaceID: UUID) -> [UUID] {
        let folders = cleanup.folders
        var deleted: [UUID] = []
        for id in folders.credentialIDs() {
            let mark = folders.workspaceMark(for: id)
            if listed.contains(id) {
                guard mark == nil else { continue }
                do {
                    try folders.markWorkspace(workspaceID, for: id)
                } catch {
                    log.warning("could not mark the settings folder of credential \(id.contractString) with its workspace")
                }
            } else if mark == workspaceID && (!listed.isEmpty || discarded.contains(id)) {
                do {
                    try AccountFolderRemoval.remove(id, from: folders, confirmed: false)
                    deleted.append(id)
                    log.info("deleted the settings folder of credential \(id.contractString): the server does not list it")
                } catch AccountFolderRemoval.Refusal.ownershipUnproven {
                    log.warning("kept the settings folder of credential \(id.contractString) because ownership could not be verified")
                } catch {
                    log.warning("could not delete the settings folder of credential \(id.contractString)")
                }
            }
        }
        return deleted.sorted { $0.uuidString < $1.uuidString }
    }
}
