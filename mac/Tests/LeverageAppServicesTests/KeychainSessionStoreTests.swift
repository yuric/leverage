#if canImport(Security)
import Foundation
import LeverageKit
import LeverageTestSupport
import Security
import Testing

@testable import LeverageAppServices

/// A Keychain file of the test's own, in a temporary folder: never the
/// owner's login Keychain. It is deleted with the folder.
private final class TestKeychain: @unchecked Sendable {
    let folder: TemporaryFolder
    let keychain: SecKeychain

    init() throws {
        folder = try TemporaryFolder(prefix: "keychain-test")
        let path = folder.url.appendingPathComponent("test.keychain-db").path
        let password = "made-up-keychain-password"
        var made: SecKeychain?
        let status = SecKeychainCreate(path, UInt32(password.utf8.count), password, false, nil, &made)
        guard status == errSecSuccess, let made else { throw SessionStoreError.keychain(status: status) }
        keychain = made
        _ = SecKeychainUnlock(made, UInt32(password.utf8.count), password, true)
    }

    deinit {
        SecKeychainDelete(keychain)
        folder.remove()
    }

    func store(appOnly: Bool = true) -> KeychainSessionStore {
        KeychainSessionStore(service: "com.example.leverage-test", account: "owner", appOnly: appOnly, keychain: keychain)
    }

    /// An item as an earlier version saved it: readable by the app and by
    /// another program (it named the helper).
    func addEarlierItem(_ token: String, alsoTrusting other: String) throws {
        var own: SecTrustedApplication?
        var otherApplication: SecTrustedApplication?
        _ = SecTrustedApplicationCreateFromPath(nil, &own)
        _ = SecTrustedApplicationCreateFromPath(other, &otherApplication)
        var access: SecAccess?
        let created = SecAccessCreate(
            "Leverage sign-in" as CFString, [own!, otherApplication!] as CFArray, &access)
        guard created == errSecSuccess, let access else { throw SessionStoreError.keychain(status: created) }
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.example.leverage-test",
            kSecAttrAccount as String: "owner",
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccess as String: access,
            kSecUseKeychain as String: keychain,
        ]
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw SessionStoreError.keychain(status: status) }
    }
}

@Suite("The hosted session's Keychain item (FR-188)", .serialized)
struct KeychainSessionStoreTests {
    @Test("the hosted session's item names the app alone in its access list, never the helper")
    func appOnlyAccessList() throws {
        let keychain = try TestKeychain()
        let store = keychain.store()
        try store.save("lvh_madeUpHostedSessionOne")
        #expect(try store.load() == "lvh_madeUpHostedSessionOne")
        let programs = try #require(try store.trustedPrograms())
        #expect(programs == [try KeychainSessionStore.ownProgram()])
        #expect(!programs.contains { $0.hasSuffix("LeverageHelper") })
        // A second save changes the value in place and keeps the list.
        try store.save("lvh_madeUpHostedSessionTwo")
        #expect(try store.load() == "lvh_madeUpHostedSessionTwo")
        #expect(try store.trustedPrograms() == [try KeychainSessionStore.ownProgram()])
    }

    @Test("an item an earlier version saved for the app and the helper gets the app's list at the first read")
    func migratesEarlierItem() throws {
        let keychain = try TestKeychain()
        try keychain.addEarlierItem("lvh_madeUpEarlierSession", alsoTrusting: "/usr/bin/true")
        let store = keychain.store()
        #expect(try store.trustedPrograms()?.contains("/usr/bin/true") == true)
        #expect(try store.load() == "lvh_madeUpEarlierSession")
        #expect(try store.trustedPrograms() == [try KeychainSessionStore.ownProgram()])
        #expect(try store.load() == "lvh_madeUpEarlierSession", "the value is kept")
    }

    // `HostedAccountAccess` binds an earlier build's lease only to a hosted
    // session the Keychain dates no later than the lease was last seen.
    @Test("the Keychain dates the session at its last save, and none when there is no session")
    func datesTheLastSave() throws {
        let keychain = try TestKeychain()
        let store = keychain.store()
        #expect(try store.writtenAt() == nil)
        let before = Date()
        try store.save("lvh_madeUpHostedSessionOne")
        let first = try #require(try store.writtenAt())
        #expect(abs(first.timeIntervalSince(before)) < 5)
        _ = try store.load()
        #expect(try store.writtenAt() == first, "a read moves nothing")
        Thread.sleep(forTimeInterval: 2.1)
        try store.save("lvh_madeUpHostedSessionTwo")
        #expect(try #require(try store.writtenAt()).timeIntervalSince(first) >= 1)
        try store.clear()
        #expect(try store.writtenAt() == nil)
    }

    @Test("an earlier version's item written anew for its access list keeps answering the date from before, until the next save")
    func accessChangeKeepsTheDate() throws {
        let keychain = try TestKeychain()
        try keychain.addEarlierItem("lvh_madeUpEarlierSession", alsoTrusting: "/usr/bin/true")
        let store = keychain.store()
        let saved = try #require(try store.writtenAt())
        Thread.sleep(forTimeInterval: 2.1)
        #expect(try store.load() == "lvh_madeUpEarlierSession")
        #expect(try store.trustedPrograms() == [try KeychainSessionStore.ownProgram()], "written anew")
        #expect(try store.writtenAt() == saved)
        // Another process finds only the Keychain's own, later date.
        #expect(try #require(try keychain.store().writtenAt()).timeIntervalSince(saved) >= 1)
        try store.save("lvh_madeUpNewSession")
        #expect(try #require(try store.writtenAt()).timeIntervalSince(saved) >= 1)
    }

    @Test("a save over an earlier version's item also gives it the app's list, in place")
    func saveMigrates() throws {
        let keychain = try TestKeychain()
        try keychain.addEarlierItem("lvh_madeUpEarlierSession", alsoTrusting: "/usr/bin/true")
        let store = keychain.store()
        try store.save("lvh_madeUpNewSession")
        #expect(try store.load() == "lvh_madeUpNewSession")
        #expect(try store.trustedPrograms() == [try KeychainSessionStore.ownProgram()])
    }

    @Test("a read while saves run finds a session every time, never none")
    func readDuringWrite() async throws {
        let keychain = try TestKeychain()
        let store = keychain.store()
        try store.save("lvh_madeUpSession-0")
        let writer = Task.detached {
            for index in 1...40 { try? store.save("lvh_madeUpSession-\(index)") }
        }
        var missing = 0
        for _ in 0..<200 where (try? store.load()) == nil { missing += 1 }
        await writer.value
        #expect(missing == 0)
        #expect(try store.load() == "lvh_madeUpSession-40")
    }

    @Test("reads while an earlier version's item is given the new list never find it missing")
    func readDuringMigration() async throws {
        let keychain = try TestKeychain()
        try keychain.addEarlierItem("lvh_madeUpEarlierSession", alsoTrusting: "/usr/bin/true")
        let store = keychain.store()
        let other = keychain.store()
        let reader = Task.detached { (0..<100).filter { _ in (try? other.load()) == nil }.count }
        let missingHere = (0..<100).filter { _ in (try? store.load()) == nil }.count
        #expect(missingHere == 0)
        #expect(await reader.value == 0)
        #expect(try store.trustedPrograms() == [try KeychainSessionStore.ownProgram()])
    }

    @Test("an ordinary item keeps the Keychain's default access")
    func ordinaryItem() throws {
        let keychain = try TestKeychain()
        let store = keychain.store(appOnly: false)
        try store.save("lvs_madeUpOwnerSession")
        #expect(try store.load() == "lvs_madeUpOwnerSession")
        try store.clear()
        #expect(try store.load() == nil)
    }
}
#endif
