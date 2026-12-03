import Foundation
import LeverageKit
import Testing
#if canImport(Security)
import Security
#endif

@testable import LeverageHelper

@Suite("API token vaults")
struct TokenVaultsTests {
    private let bundleExecutable = URL(fileURLWithPath: "/Example/Leverage.app/Contents/MacOS/LeverageHelper")

    @Test("the test program uses memory even without the override")
    func testExecutableUsesMemory() throws {
        let executableURL = try #require(Bundle.main.executableURL)
        #expect(TokenVaults.make(executableURL: executableURL, environment: [:]) is MemoryTokenVault)
    }

    @Test("a bundled helper also uses memory when the override is set")
    func bundleUsesMemoryWithOverride() {
        let vault = TokenVaults.make(
            executableURL: bundleExecutable, environment: [EnvironmentKeys.tokenStore: "memory"])
        #expect(vault is MemoryTokenVault)
    }

    @Test("the bundled helper selects the platform vault without opening it")
    func bundleDefault() {
        let vault = TokenVaults.make(executableURL: bundleExecutable, environment: [:])
        #if canImport(Security)
        #expect(vault is KeychainTokenVault)
        #else
        #expect(vault is MemoryTokenVault)
        #endif
    }

    #if canImport(Security)
    @Test("a Keychain record needs the provider metadata written alongside its value")
    func storedProvider() throws {
        let sample = ProviderToken(provider: .grokApi, value: "LVRG-TOKEN-000000000707")
        var item = KeychainTokenVault.attributes(for: sample)
        #expect(item[kSecAttrGeneric as String] == Data(sample.provider.rawValue.utf8))
        let matches = try KeychainTokenVault.token(in: item) == sample
        #expect(matches)
        item[kSecAttrGeneric as String] = nil
        #expect(throws: TokenVaultFailure.unboundProvider) { try KeychainTokenVault.token(in: item) }
        item[kSecAttrGeneric as String] = Data(Provider.codex.rawValue.utf8)
        #expect(throws: TokenVaultFailure.unboundProvider) { try KeychainTokenVault.token(in: item) }
    }

    // Pure functions over attributes only: no test opens the Keychain.
    @Test("a Keychain item's workspace mark is its comment, exactly a workspace ID")
    func keychainWorkspaceMark() throws {
        let credential = UUID(), workspace = UUID()
        var item: [String: Any] = [kSecAttrAccount as String: credential.contractString]
        #expect(KeychainTokenVault.item(in: item) == TokenVaultItem(credentialID: credential, workspaceID: nil))
        item.merge(KeychainTokenVault.mark(workspace)) { _, mark in mark }
        #expect(KeychainTokenVault.item(in: item) == TokenVaultItem(credentialID: credential, workspaceID: workspace))
        for comment in [workspace.uuidString, " \(workspace.contractString)", "workspace", ""] {
            item[kSecAttrComment as String] = comment
            #expect(KeychainTokenVault.item(in: item)?.workspaceID == nil, "\(comment)")
        }
        for account in [credential.uuidString, "not an id", ""] {
            #expect(KeychainTokenVault.item(in: [kSecAttrAccount as String: account]) == nil, "\(account)")
        }
        #expect(KeychainTokenVault.item(in: [:]) == nil)
    }
    #endif

    @Test("memory vault lists, marks and deletes only a token marked with the workspace")
    func memoryVaultMarks() throws {
        let vault = MemoryTokenVault()
        let id = UUID(), workspace = UUID(), other = UUID()
        try vault.store(ProviderToken(provider: .openrouter, value: "LVRG-TOKEN-000000000804"), credentialID: id)
        #expect(try vault.savedItems() == [TokenVaultItem(credentialID: id, workspaceID: nil)])

        try vault.delete(credentialID: id, markedWith: workspace)
        #expect(try vault.read(credentialID: id) != nil, "an unmarked token is not deleted by mark")
        try vault.mark(credentialID: id, workspaceID: other)
        try vault.delete(credentialID: id, markedWith: workspace)
        #expect(try vault.read(credentialID: id) != nil, "another workspace's token is not deleted")
        try vault.mark(credentialID: id, workspaceID: workspace)
        #expect(try vault.savedItems() == [TokenVaultItem(credentialID: id, workspaceID: workspace)])
        try vault.delete(credentialID: id, markedWith: workspace)
        #expect(try vault.read(credentialID: id) == nil)
        #expect(try vault.savedItems().isEmpty)
    }

    @Test("memory vault stores, replaces and deletes by credential ID")
    func memoryVault() throws {
        let vault = MemoryTokenVault()
        let first = UUID()
        let second = UUID()
        let token = ProviderToken(provider: .openrouter, value: "LVRG-TOKEN-bf493a02950e")
        let newToken = ProviderToken(provider: .geminiApi, value: "LVRG-TOKEN-beef310cd75a")

        try vault.store(token, credentialID: first)
        try vault.store(token, credentialID: second)
        let firstStoreSucceeded = try vault.read(credentialID: first) == token
        #expect(firstStoreSucceeded)
        try vault.store(newToken, credentialID: first)
        let replacementSucceeded = try vault.read(credentialID: first) == newToken
        #expect(replacementSucceeded)
        try vault.delete(credentialID: first)
        try vault.delete(credentialID: first)
        let firstIsGone = try vault.read(credentialID: first) == nil
        let secondIsPresent = try vault.read(credentialID: second) == token
        #expect(firstIsGone)
        #expect(secondIsPresent)
    }
}

/// Models a Keychain that refuses access without calling the Security API.
struct LockedTestVault: TokenVault {
    func store(_ token: ProviderToken, credentialID: UUID) throws { throw CocoaError(.fileWriteNoPermission) }
    func read(credentialID: UUID) throws -> ProviderToken? { throw CocoaError(.fileReadNoPermission) }
    func delete(credentialID: UUID) throws { throw CocoaError(.fileWriteNoPermission) }
    func savedItems() throws -> [TokenVaultItem] { throw CocoaError(.fileReadNoPermission) }
    func mark(credentialID: UUID, workspaceID: UUID) throws { throw CocoaError(.fileWriteNoPermission) }
    func delete(credentialID: UUID, markedWith workspaceID: UUID) throws { throw CocoaError(.fileWriteNoPermission) }
}
