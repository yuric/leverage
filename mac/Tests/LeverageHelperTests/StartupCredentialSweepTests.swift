import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

// At start-up the helper deletes a Keychain item or accounts folder the
// server does not list, with guards (the owner's answer of 2026-12-03,
// "Yes, with guards"): only what it marked with the workspace the server
// answered for, and only when the server lists at least one credential.
// Every test uses the in-memory vault and a temporary support folder,
// never the Keychain or a real home folder.
@Suite("Start-up credential sweep", .timeLimit(.minutes(Patience.minutes(1))))
struct StartupCredentialSweepTests {
    let workspace = UUID()

    /// A sweep over a fresh rig, its cleanup and its vault.
    struct Setup {
        let rig: HelperRig
        let vault: MemoryTokenVault
        let cleanup: CredentialCleanup

        init() throws {
            rig = try HelperRig()
            vault = MemoryTokenVault()
            cleanup = CredentialCleanup(folders: rig.folders, pending: PendingTokens(), vault: vault,
                                        requests: RunningRequests(), log: quietLog)
        }

        func sweep(limit: Duration = Patience.scaled(.seconds(10))) async -> StartupCredentialSweep.Outcome {
            await StartupCredentialSweep(api: rig.api, cleanup: cleanup, limit: limit, log: quietLog).run()
        }

        func lists(_ workspace: UUID, _ ids: [UUID]) {
            rig.api.script { $0.listCredentials = { HelperCredentialList(workspaceID: workspace, credentialIDs: ids) } }
        }

        /// A token and an account folder of `id`, both marked with `workspace`
        /// when it is given, as an add of a helper that knew it saves them.
        func saved(_ id: UUID, markedWith workspace: UUID?) throws -> URL {
            try vault.store(ProviderToken(provider: .openrouter, value: "LVRG-TOKEN-000000000801"), credentialID: id)
            if let workspace { try vault.mark(credentialID: id, workspaceID: workspace) }
            let folder = try cleanup.createFolder(for: id)
            if let workspace { try rig.folders.markWorkspace(workspace, for: id) }
            return folder
        }

        func hasToken(_ id: UUID) throws -> Bool { try vault.read(credentialID: id) != nil }
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test("a token and a folder of this workspace the server does not list are deleted; listed ones are kept")
    func deletesUnlistedKeepsListed() async throws {
        let setup = try Setup()
        let listed = UUID(), unlisted = UUID()
        let keptFolder = try setup.saved(listed, markedWith: workspace)
        let goneFolder = try setup.saved(unlisted, markedWith: workspace)
        setup.lists(workspace, [listed])

        let outcome = await setup.sweep()

        #expect(outcome == .swept(deletedTokens: [unlisted], deletedFolders: [unlisted]))
        #expect(try setup.hasToken(listed))
        #expect(exists(keptFolder))
        #expect(try !setup.hasToken(unlisted))
        #expect(!exists(goneFolder))
        #expect(setup.rig.calls(.listHelperCredentials).count == 1)
    }

    @Test("an empty list from the server deletes nothing")
    func emptyListDeletesNothing() async throws {
        let setup = try Setup()
        let id = UUID()
        let folder = try setup.saved(id, markedWith: workspace)
        setup.lists(workspace, [])

        #expect(await setup.sweep() == .keptAll(.serverListsNone))
        #expect(try setup.hasToken(id))
        #expect(exists(folder))
        // The workspace is known, so what is saved from now on is marked.
        #expect(setup.cleanup.workspace.id == workspace)
    }

    @Test("a confirmed abandoned login cleans its own folder after relaunch even when the workspace is empty")
    func interruptedAbandonment() async throws {
        let setup = try Setup()
        let retired = UUID(), unrelated = UUID(), other = UUID()
        let retiredFolder = try setup.saved(retired, markedWith: workspace)
        let unrelatedFolder = try setup.saved(unrelated, markedWith: workspace)
        let otherFolder = try setup.saved(other, markedWith: UUID())
        let workspace = self.workspace
        setup.rig.api.script {
            $0.listCredentials = {
                HelperCredentialList(workspaceID: workspace, credentialIDs: [], discardedLoginIDs: [retired, other])
            }
        }

        #expect(await setup.sweep() == .swept(deletedTokens: [], deletedFolders: [retired]))
        #expect(!exists(retiredFolder))
        #expect(exists(unrelatedFolder))
        #expect(exists(otherFolder))
        #expect(try setup.hasToken(retired))
    }

    @Test("a failed read deletes nothing and leaves the workspace unknown")
    func failedReadDeletesNothing() async throws {
        let setup = try Setup()
        let id = UUID()
        let folder = try setup.saved(id, markedWith: workspace)
        setup.rig.api.script { $0.listCredentials = { throw MadeUpFailure() } }

        #expect(await setup.sweep() == .keptAll(.readFailed))
        #expect(try setup.hasToken(id))
        #expect(exists(folder))
        #expect(setup.cleanup.workspace.id == nil)
    }

    @Test("a read that does not answer within the limit deletes nothing")
    func slowReadDeletesNothing() async throws {
        let setup = try Setup()
        let id = UUID()
        let folder = try setup.saved(id, markedWith: workspace)
        setup.rig.api.script {
            $0.listCredentials = {
                try await Task.sleep(for: .seconds(600))
                return HelperCredentialList(workspaceID: workspace, credentialIDs: [UUID()])
            }
        }

        #expect(await setup.sweep(limit: .milliseconds(100)) == .keptAll(.readFailed))
        #expect(try setup.hasToken(id))
        #expect(exists(folder))
    }

    @Test("another workspace's items and unmarked items are never deleted")
    func otherWorkspaceAndUnmarkedUntouched() async throws {
        let setup = try Setup()
        let other = UUID()
        let theirs = UUID(), unmarked = UUID(), listed = UUID()
        let theirFolder = try setup.saved(theirs, markedWith: other)
        let unmarkedFolder = try setup.saved(unmarked, markedWith: nil)
        _ = try setup.saved(listed, markedWith: workspace)
        setup.lists(workspace, [listed])

        #expect(await setup.sweep() == .swept(deletedTokens: [], deletedFolders: []))
        #expect(try setup.hasToken(theirs))
        #expect(exists(theirFolder))
        #expect(try setup.hasToken(unmarked))
        #expect(exists(unmarkedFolder))
        #expect(setup.vault.workspace(of: theirs) == other)
        #expect(setup.vault.workspace(of: unmarked) == nil)
        #expect(setup.rig.folders.workspaceMark(for: unmarked) == nil)
    }

    @Test("an unmarked item the server lists is marked with its workspace, so a later sweep can delete it")
    func listedUnmarkedItemsAreMarked() async throws {
        let setup = try Setup()
        let id = UUID(), anchor = UUID()
        let folder = try setup.saved(id, markedWith: nil)
        _ = try setup.saved(anchor, markedWith: workspace)
        setup.lists(workspace, [id, anchor])

        #expect(await setup.sweep() == .swept(deletedTokens: [], deletedFolders: []))
        #expect(setup.vault.workspace(of: id) == workspace)
        #expect(setup.rig.folders.workspaceMark(for: id) == workspace)

        // The owner removed it while the helper was not there to forget it.
        setup.lists(workspace, [anchor])
        #expect(await setup.sweep() == .swept(deletedTokens: [id], deletedFolders: [id]))
        #expect(try !setup.hasToken(id))
        #expect(!exists(folder))
    }

    @Test("a marked folder the helper cannot prove it made is kept")
    func unownedFolderKept() async throws {
        let setup = try Setup()
        let listed = UUID(), id = UUID()
        _ = try setup.saved(listed, markedWith: workspace)
        // Made without the ownership record, as by another program.
        let folder = try setup.rig.folders.createFresh(for: id)
        try setup.rig.folders.markWorkspace(workspace, for: id)
        setup.lists(workspace, [listed])

        #expect(await setup.sweep() == .swept(deletedTokens: [], deletedFolders: []))
        #expect(exists(folder))
    }

    @Test("a link in the accounts folder is never followed")
    func linkNeverFollowed() async throws {
        let setup = try Setup()
        let listed = UUID(), id = UUID()
        _ = try setup.saved(listed, markedWith: workspace)
        let elsewhere = try setup.rig.folder.folder("elsewhere")
        try Data("\(workspace.contractString)\n".utf8).write(to: elsewhere.appendingPathComponent(".leverage-workspace"))
        try Data("keep".utf8).write(to: elsewhere.appendingPathComponent("file"))
        try FileManager.default.createSymbolicLink(at: setup.rig.folders.folder(for: id), withDestinationURL: elsewhere)
        setup.lists(workspace, [listed])

        #expect(await setup.sweep() == .swept(deletedTokens: [], deletedFolders: []))
        #expect(exists(elsewhere.appendingPathComponent("file")))
        #expect(setup.rig.folders.workspaceMark(for: id) == nil)
    }

    @Test("what an add saves once the workspace is known is marked with it")
    func addsAreMarked() async throws {
        let setup = try Setup()
        setup.lists(workspace, [])
        _ = await setup.sweep()
        let id = UUID()

        _ = try setup.cleanup.createFolder(for: id)
        try setup.vault.store(ProviderToken(provider: .openrouter, value: "LVRG-TOKEN-000000000802"), credentialID: id)
        setup.cleanup.tokenSaved(id)

        #expect(setup.rig.folders.workspaceMark(for: id) == workspace)
        #expect(setup.vault.workspace(of: id) == workspace)
    }

    // The race: a secret saved after the list was read and before the
    // delete. Only this helper's requests save a token or make an account
    // folder, and the sweep finishes before the request loop's first look,
    // so no add of this helper runs while it sweeps.
    @Test("the sweep finishes before the request loop's first look")
    func sweepsBeforeTheLoop() async throws {
        let rig = try HelperRig()
        let vault = MemoryTokenVault()
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog, vault: vault)
        let listed = UUID(), unlisted = UUID()
        for id in [listed, unlisted] {
            try vault.store(ProviderToken(provider: .openrouter, value: "LVRG-TOKEN-000000000803"), credentialID: id)
            try vault.mark(credentialID: id, workspaceID: workspace)
        }
        let atFirstLook = Locked<Bool?>(nil)
        let ws = workspace
        rig.api.script {
            $0.listCredentials = {
                try await Task.sleep(for: .milliseconds(200))
                return HelperCredentialList(workspaceID: ws, credentialIDs: [listed])
            }
            $0.next = { _ in
                if atFirstLook.value == nil { atFirstLook.value = (try? vault.read(credentialID: unlisted)) == nil }
                try await Task.sleep(for: .milliseconds(20))
                return HelperNext(request: nil)
            }
        }

        let loop = Task { await runtime.run() }
        #expect(await eventually { atFirstLook.value != nil })
        await runtime.shutdown()
        _ = await loop.value

        #expect(atFirstLook.value == true)
        #expect(rig.api.calls.first?.operation == .listHelperCredentials)
        #expect(try vault.read(credentialID: listed) != nil)
    }
}

private struct MadeUpFailure: Error {}
