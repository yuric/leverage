import Foundation
import LeverageKit

public enum SubscriptionStoreError: Error, Equatable, Sendable {
    /// The file could not be written; its path.
    case writeFailed(path: String)
}

/// `SubscriptionStoring` on one small JSON file in the support folder, mode
/// 0600: the subscription's state as this Mac last learned it (FR-023). It
/// is kept outside the event log. Of the payment method it holds only the
/// summary of FR-016 (its kind, and for a card its brand, last four digits
/// and expiry date), and it holds no secret. A new store on the same folder
/// reads what the last one wrote, so the account row shows the plan at once
/// when the app opens.
///
/// Version 2 keeps one snapshot per hosted account, by its id:
/// `{"version":2,"accounts":{"<id>":<snapshot>}}`. A snapshot is given back
/// only for its own account, so signing out, or another account signing
/// in, hides it without deleting it, with the owner's payment notes. A file
/// of version 1, a bare snapshot written before snapshots named their
/// account, belongs to no one: it is never shown, and the next save
/// replaces it.
public final class SubscriptionStore: SubscriptionStoring, @unchecked Sendable {
    public static let fileName = "subscription.json"
    static let version = 2

    private struct File: Codable {
        var version: Int
        var accounts: [String: SubscriptionSnapshot]
    }

    private let folder: URL
    private let file: URL
    /// Serializes this store's reads and writes; the file itself is replaced whole.
    private let lock = NSLock()

    /// `folder` is the support folder the file is kept in.
    public init(folder: URL) {
        self.folder = folder
        file = folder.appendingPathComponent(Self.fileName)
    }

    private static func key(_ account: UUID) -> String { account.uuidString.lowercased() }

    /// The accounts' snapshots in the file; none when it is missing, of an
    /// earlier version or cannot be read. A snapshot that cannot be read is
    /// left out alone.
    private func read() -> [String: SubscriptionSnapshot] {
        struct Header: Decodable { let version: Int? }
        struct Lenient: Decodable {
            let accounts: [String: Entry]
            struct Entry: Decodable {
                let snapshot: SubscriptionSnapshot?
                init(from decoder: any Decoder) throws { snapshot = try? SubscriptionSnapshot(from: decoder) }
            }
        }
        guard let data = FileManager.default.contents(atPath: file.path),
              (try? JSONDecoder.subscription.decode(Header.self, from: data))?.version == Self.version,
              let file = try? JSONDecoder.subscription.decode(Lenient.self, from: data)
        else { return [:] }
        return file.accounts.compactMapValues(\.snapshot)
    }

    /// The snapshot kept for `account`; `.none` when there is none or the
    /// file cannot be read.
    public func load(account: UUID) -> SubscriptionSnapshot {
        lock.withLock { read()[Self.key(account)] ?? .none }
    }

    /// Keeps the snapshot for `account`, leaving every other account's. The
    /// file is written beside its place and moved in, so a failed write keeps
    /// what was there.
    public func save(_ snapshot: SubscriptionSnapshot, account: UUID) throws {
        try lock.withLock {
            var accounts = read()
            accounts[Self.key(account)] = snapshot
            do {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try JSONEncoder.subscription.encode(File(version: Self.version, accounts: accounts))
                    .write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } catch {
                throw SubscriptionStoreError.writeFailed(path: file.path)
            }
        }
    }
}

/// `SubscriptionPlansStoring` on one small JSON file beside
/// `subscription.json`, mode 0600: the plan list the subscription service
/// last answered with, its features and No subscription's settings included
/// (FR-191), written in the service's own shape. A file kept before plan
/// features, with `plans` alone, still reads. It holds nothing private, and
/// it is kept outside the event log.
public final class SubscriptionPlansStore: SubscriptionPlansStoring, @unchecked Sendable {
    public static let fileName = "subscription-plans.json"

    private let folder: URL
    private let file: URL
    private let lock = NSLock()

    /// `folder` is the support folder the file is kept in.
    public init(folder: URL) {
        self.folder = folder
        file = folder.appendingPathComponent(Self.fileName)
    }

    /// The stored list; nil when the file is missing or cannot be read.
    public func load() -> SubscriptionPlanList? {
        lock.withLock {
            guard let data = FileManager.default.contents(atPath: file.path) else { return nil }
            return try? JSONDecoder().decode(SubscriptionPlanList.self, from: data)
        }
    }

    /// Writes the list beside its place and moves it in, so a failed write
    /// keeps the list that was there.
    public func save(_ plans: SubscriptionPlanList) throws {
        try lock.withLock {
            do {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(plans).write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } catch {
                throw SubscriptionStoreError.writeFailed(path: file.path)
            }
        }
    }
}
