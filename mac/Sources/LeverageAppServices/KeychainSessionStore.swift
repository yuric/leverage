import Foundation
import LeverageKit

#if canImport(Security)
import Security
#endif

/// The session in the owner's login Keychain, as one generic password: the
/// Mac side's first persistence mechanism (MA-7). Making one touches no
/// Keychain; only `load`, `save` and `clear` do. With the ad-hoc signature a
/// rebuilt app may ask the owner once to allow it; if the read fails the
/// app shows sign-in. Its tests use a Keychain file of their own, never the
/// owner's.
///
/// `save` changes an item in place and adds one only when there is none, so
/// a read at the same time finds the earlier session or the new one, never
/// none.
public final class KeychainSessionStore: SessionWriteDating, @unchecked Sendable {
    public let service: String
    public let account: String
    /// When true, the item's access list names the app alone: no other
    /// program, the helper included, reads it without asking the owner.
    /// The hosted session's item is such an item; the app gives the session
    /// to the helper it launches (FR-188). An item an earlier version saved
    /// with a longer list is given this one at the first read.
    public let appOnly: Bool

    #if canImport(Security)
    /// The Keychain file the item is in; nil for the owner's default.
    private let keychain: SecKeychain?
    #endif
    /// Held by every load, save and clear of every store in the process.
    /// Only the app reads an app-only item, so this lock orders every read
    /// of it: an item written anew while it is held (an earlier version's,
    /// given the new access list) is never seen missing.
    private static let lock = NSRecursiveLock()
    private var accessChecked = false
    /// The item's date before this store wrote it anew for its access list
    /// (`restrictToApp`), which is not a new session.
    private var writtenBeforeAccessChange: Date?

    public convenience init(service: String = "leverage", account: String = "owner-session", appOnly: Bool = false) {
        #if canImport(Security)
        self.init(service: service, account: account, appOnly: appOnly, keychain: nil)
        #else
        self.init(service: service, account: account, appOnly: appOnly, unused: ())
        #endif
    }

    #if canImport(Security)
    /// A store in the Keychain file `keychain`: what the tests use.
    init(service: String, account: String, appOnly: Bool, keychain: SecKeychain?) {
        self.service = service
        self.account = account
        self.appOnly = appOnly
        self.keychain = keychain
    }

    private var query: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let keychain { query[kSecMatchSearchList as String] = [keychain] }
        return query
    }

    public func load() throws -> String? {
        try Self.lock.withLock {
            guard let data = try readData() else { return nil }
            if appOnly && !accessChecked {
                // A failure is tried again at the next read.
                try? restrictToApp(value: data)
            }
            return String(data: data, encoding: .utf8)
        }
    }

    public func save(_ token: String) throws {
        let data = Data(token.utf8)
        try Self.lock.withLock {
            defer { writtenBeforeAccessChange = nil }
            // Changed in place: a read meanwhile finds the earlier session.
            let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if update == errSecSuccess {
                // An update keeps the item's access list: an earlier
                // version's longer one is replaced here.
                if appOnly && !accessChecked { try restrictToApp(value: data) }
                return
            }
            guard update == errSecItemNotFound else { throw SessionStoreError.keychain(status: update) }
            try add(data)
        }
    }

    public func clear() throws {
        try Self.lock.withLock {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw SessionStoreError.keychain(status: status)
            }
        }
    }

    /// The Keychain's modification date of the item: when the session was
    /// last saved. Writing an earlier version's item anew for its access
    /// list moves that date; for the rest of this process the date from
    /// before is answered.
    public func writtenAt() throws -> Date? {
        try Self.lock.withLock {
            if let writtenBeforeAccessChange { return writtenBeforeAccessChange }
            return try modificationDate()
        }
    }

    private func modificationDate() throws -> Date? {
        var search = query
        search[kSecReturnAttributes as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let attributes = found as? [String: Any] else {
            throw SessionStoreError.keychain(status: status)
        }
        return attributes[kSecAttrModificationDate as String] as? Date
    }

    private func readData() throws -> Data? {
        var search = query
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data else {
            throw SessionStoreError.keychain(status: status)
        }
        return data
    }

    private func add(_ data: Data) throws {
        var item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrLabel as String: "Leverage sign-in",
        ]
        if let keychain { item[kSecUseKeychain as String] = keychain }
        if appOnly {
            item[kSecAttrAccess as String] = try Self.appOnlyAccess(label: "Leverage sign-in")
        } else {
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        }
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw SessionStoreError.keychain(status: added) }
        if appOnly { accessChecked = true }
    }

    // MARK: - The access list

    /// Gives the item the access list of the app alone, unless it has it,
    /// keeping `value`. Changing an item's list in place asks the owner, so
    /// the item is written anew instead, removed and added at once under
    /// the lock every read of it takes.
    private func restrictToApp(value: Data) throws {
        guard let item = try itemReference() else { return }
        var current: SecAccess?
        let status = SecKeychainItemCopyAccess(item, &current)
        guard status == errSecSuccess, let current else { throw SessionStoreError.keychain(status: status) }
        if try Self.isAppOnly(current) {
            accessChecked = true
            return
        }
        let written = try? modificationDate()
        let removed = SecItemDelete(query as CFDictionary)
        guard removed == errSecSuccess || removed == errSecItemNotFound else {
            throw SessionStoreError.keychain(status: removed)
        }
        try add(value)
        writtenBeforeAccessChange = written
    }

    private func itemReference() throws -> SecKeychainItem? {
        var search = query
        search[kSecReturnRef as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let found, CFGetTypeID(found) == SecKeychainItemGetTypeID() else {
            throw SessionStoreError.keychain(status: status)
        }
        return (found as! SecKeychainItem)
    }

    /// The paths of the programs the item's access list lets read it; nil
    /// when any program may, or there is no item.
    func trustedPrograms() throws -> [String]? {
        guard let item = try itemReference() else { return nil }
        var access: SecAccess?
        let status = SecKeychainItemCopyAccess(item, &access)
        guard status == errSecSuccess, let access else { throw SessionStoreError.keychain(status: status) }
        return try Self.trustedPrograms(of: access)
    }

    /// An access list that names only the calling program, by its code
    /// signature as the Keychain records it.
    static func appOnlyAccess(label: String) throws -> SecAccess {
        var own: SecTrustedApplication?
        var status = SecTrustedApplicationCreateFromPath(nil, &own)
        guard status == errSecSuccess, let own else { throw SessionStoreError.keychain(status: status) }
        var access: SecAccess?
        status = SecAccessCreate(label as CFString, [own] as CFArray, &access)
        guard status == errSecSuccess, let access else { throw SessionStoreError.keychain(status: status) }
        return access
    }

    /// The calling program's path as a trusted application records it.
    static func ownProgram() throws -> String {
        var own: SecTrustedApplication?
        let status = SecTrustedApplicationCreateFromPath(nil, &own)
        guard status == errSecSuccess, let own else { throw SessionStoreError.keychain(status: status) }
        return try path(of: own)
    }

    static func isAppOnly(_ access: SecAccess) throws -> Bool {
        try trustedPrograms(of: access) == [ownProgram()]
    }

    /// Every program an entry of `access` that allows reading the secret
    /// names, sorted, without repeats; nil when such an entry allows any
    /// program.
    static func trustedPrograms(of access: SecAccess) throws -> [String]? {
        var list: CFArray?
        let status = SecAccessCopyACLList(access, &list)
        guard status == errSecSuccess, let entries = list as? [SecACL] else {
            throw SessionStoreError.keychain(status: status)
        }
        var programs = Set<String>()
        for entry in entries {
            let authorizations = SecACLCopyAuthorizations(entry) as? [String] ?? []
            let reads = authorizations.contains(kSecACLAuthorizationDecrypt as String)
                || authorizations.contains(kSecACLAuthorizationAny as String)
            guard reads else { continue }
            var applications: CFArray?
            var description: CFString?
            var prompt = SecKeychainPromptSelector()
            let copied = SecACLCopyContents(entry, &applications, &description, &prompt)
            guard copied == errSecSuccess else { throw SessionStoreError.keychain(status: copied) }
            guard let applications = applications as? [SecTrustedApplication] else { return nil }
            for application in applications { programs.insert(try path(of: application)) }
        }
        return programs.sorted()
    }

    private static func path(of application: SecTrustedApplication) throws -> String {
        var data: CFData?
        let status = SecTrustedApplicationCopyData(application, &data)
        guard status == errSecSuccess, let data = data as Data? else { throw SessionStoreError.keychain(status: status) }
        return String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
    }
    #else
    private init(service: String, account: String, appOnly: Bool, unused: Void) {
        self.service = service
        self.account = account
        self.appOnly = appOnly
    }

    public func load() throws -> String? { nil }
    public func writtenAt() throws -> Date? { nil }
    public func save(_ token: String) throws { throw SessionStoreError.keychain(status: -1) }
    public func clear() throws {}
    #endif
}
