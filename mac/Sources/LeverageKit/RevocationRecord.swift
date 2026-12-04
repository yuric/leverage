import Foundation

/// What the record of revocations says when it is asked.
public enum RevocationState: Equatable, Sendable {
    /// No revocation is pending.
    case absent
    /// A revocation is pending: a sign-out, an expiry or a refusal that the
    /// device API has not acknowledged, or a hosted session signed out here.
    case present
    /// The record cannot be read. Every caller treats it as `present`.
    case unreadable
}

/// The durable record of revocations: a folder in the support folder,
/// `revoked-leases/`, of empty files whose names hold no secret. A
/// revocation is recorded exactly when one of its files is written; while
/// any lease file is there, no stored lease is reopened offline or renewed.
///
/// - A lease's file is named by the SHA-256 of its local token, the name
///   builds before this one also look for, and `pending` when the lease
///   cannot be read. A lease's file goes when the device API acknowledges
///   that lease's revocation, `pending` when the cleanup that read the
///   stored lease again acknowledged it and no revocation began meanwhile,
///   and the rest when a new grant replaces the lease, except the files of
///   revocations still waiting.
/// - A hosted session the owner signed out of here has a file
///   `session-<SHA-256 of its bearer>`, or `session-unknown` when the bearer
///   could not be read, so that a bearer the Keychain failed to forget is
///   never used again. These go only when the owner signs in again.
/// - A hosted account the account service confirmed as deleted has a file
///   `account-<SHA-256 of its id>`: no lease of that account is used
///   again, whichever sign-in granted it. It names an account, not a
///   lease, so it keeps no other account's lease from opening, and it
///   never goes: a deleted account does not come back.
///
/// Without a folder, as in tests and builds with no hosted account, the
/// record is kept in memory and every write succeeds.
final class RevocationRecord: @unchecked Sendable {
    static let pendingName = "pending"
    static let sessionPrefix = "session-"
    static let unknownSessionName = "session-unknown"
    static let accountPrefix = "account-"

    private let folder: URL?
    private let lock = NSLock()
    private var memory: Set<String> = []

    init(folder: URL?) {
        self.folder = folder
    }

    static func leaseName(_ localToken: String) -> String { SHA256Hasher.hex(Data(localToken.utf8)) }
    static func sessionName(_ bearer: String) -> String { sessionName(digest: SHA256Hasher.hex(Data(bearer.utf8))) }
    /// The file of a hosted session named by its SHA-256, as a lease names it.
    static func sessionName(digest: String) -> String { sessionPrefix + digest }
    /// The file of a hosted account the account service deleted.
    static func accountName(_ account: UUID) -> String {
        accountPrefix + SHA256Hasher.hex(Data(account.uuidString.lowercased().utf8))
    }

    /// Whether `name` is one of the record's files: `pending`, a lease's
    /// SHA-256, `session-unknown`, or `session-` or `account-` with a
    /// SHA-256. Any other
    /// file in the folder, such as one the Finder leaves, is not part of
    /// the record: it neither keeps a revocation pending nor is removed.
    static func isDefined(_ name: String) -> Bool {
        if name == pendingName || name == unknownSessionName { return true }
        let prefix = [sessionPrefix, accountPrefix].first(where: name.hasPrefix) ?? ""
        let digest = name.dropFirst(prefix.count)
        return digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Writes the file `name`; answers whether it is there.
    func write(_ name: String) -> Bool {
        guard let folder else {
            lock.withLock { _ = memory.insert(name) }
            return true
        }
        let file = folder.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if FileManager.default.fileExists(atPath: file.path) { return true }
            try Data().write(to: file, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch CocoaError.fileWriteFileExists {
            return true
        } catch {
            return false
        }
    }

    /// The names of the record's files there (`isDefined`); nil when the
    /// folder cannot be read for any reason but its absence.
    func names() -> Set<String>? {
        guard let folder else { return lock.withLock { memory } }
        do {
            return Set(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter(Self.isDefined))
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return []
        } catch {
            return nil
        }
    }

    /// Removes the files `which` picks; answers whether none of them is left.
    @discardableResult
    func remove(where which: (String) -> Bool) -> Bool {
        guard let folder else {
            lock.withLock { memory = memory.filter { !which($0) } }
            return true
        }
        guard let names = names() else { return false }
        var removed = true
        for name in names where which(name) {
            do {
                try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            } catch CocoaError.fileNoSuchFile {
            } catch {
                removed = false
            }
        }
        return removed
    }
}
