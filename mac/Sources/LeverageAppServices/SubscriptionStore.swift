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
/// The file, `subscription-accounts.json`, keeps one snapshot per hosted
/// account, by its id: `{"version":2,"accounts":{"<id>":<snapshot>}}`. A
/// snapshot is given back only for its own account, so signing out, or
/// another account signing in, hides it without deleting it, with the
/// owner's payment notes. A snapshot this build cannot read is kept as it
/// was written, and a file it cannot read is moved aside, not written over.
///
/// Builds before it kept one bare snapshot, for no account, in
/// `subscription.json`. That file is never written over: the first read
/// moves it aside, unchanged, to `subscription-v1.json` (or
/// `subscription-v1-2.json` and on, when that name is taken). Nothing of it
/// is shown. Its notes on a failed payment go to the one account the
/// service reports that very payment due for (`legacyNotes`). An earlier
/// build run again finds no `subscription.json`, which it reads as no
/// subscription until its own read of the service.
public final class SubscriptionStore: SubscriptionStoring, @unchecked Sendable {
    public static let fileName = "subscription-accounts.json"
    /// The file of the builds that kept one snapshot for no account.
    public static let legacyFileName = "subscription.json"
    /// Where that file is moved, unchanged.
    public static let setAsideName = "subscription-v1.json"
    static let version = 2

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

    /// The file as JSON objects: each account's snapshot as written, and
    /// which account each set-aside file's notes were given to. Empty when
    /// there is no file; `unreadable` when there is one this build cannot read.
    private struct Contents {
        var accounts: [String: Any] = [:]
        var claims: [String: String] = [:]
        var unreadable = false
    }

    private func readContents() -> Contents {
        guard let data = FileManager.default.contents(atPath: file.path) else { return Contents() }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["version"] as? Int == Self.version,
              let accounts = object["accounts"] as? [String: Any]
        else { return Contents(unreadable: true) }
        return Contents(accounts: accounts, claims: object["legacy_claims"] as? [String: String] ?? [:])
    }

    /// Writes `contents` beside the file and moves it in, so a failed write
    /// keeps what was there. A file that could not be read is moved aside first.
    private func write(_ contents: Contents) throws {
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if contents.unreadable { try setAside(file, as: "subscription-accounts-unreadable") }
            var object: [String: Any] = ["version": Self.version, "accounts": contents.accounts]
            if !contents.claims.isEmpty { object["legacy_claims"] = contents.claims }
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
                .write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            throw SubscriptionStoreError.writeFailed(path: file.path)
        }
    }

    /// Moves `source` to the first free name of `<stem>.json`,
    /// `<stem>-2.json` and on, in the same folder: nothing is written over.
    private func setAside(_ source: URL, as stem: String) throws {
        var number = 1
        while true {
            let name = number == 1 ? "\(stem).json" : "\(stem)-\(number).json"
            do {
                try FileManager.default.moveItem(at: source, to: folder.appendingPathComponent(name))
                return
            } catch CocoaError.fileWriteFileExists {
                number += 1
            }
        }
    }

    private static var setAsideStem: String { String(setAsideName.dropLast(".json".count)) }

    /// An earlier build's file, when there is one, is moved aside unchanged.
    /// One that cannot be moved stays where it is, and is still never read
    /// as any account's.
    private func setAsideLegacyFile() {
        let legacy = folder.appendingPathComponent(Self.legacyFileName)
        guard FileManager.default.fileExists(atPath: legacy.path) else { return }
        try? setAside(legacy, as: Self.setAsideStem)
    }

    /// The set-aside files, in the order they were set aside.
    private func setAsideFiles() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let numbered = names.compactMap { name -> (Int, String)? in
            if name == Self.setAsideName { return (1, name) }
            guard name.hasPrefix(Self.setAsideStem + "-"), name.hasSuffix(".json"),
                  let number = Int(name.dropFirst(Self.setAsideStem.count + 1).dropLast(".json".count))
            else { return nil }
            return (number, name)
        }
        return numbered.sorted { $0.0 < $1.0 }.map(\.1)
    }

    private static func snapshot(_ entry: Any?) -> SubscriptionSnapshot? {
        guard let entry, JSONSerialization.isValidJSONObject(entry),
              let data = try? JSONSerialization.data(withJSONObject: entry) else { return nil }
        return try? JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data)
    }

    /// The snapshot kept for `account`; `.none` when there is none or it
    /// cannot be read.
    public func load(account: UUID) -> SubscriptionSnapshot {
        lock.withLock {
            setAsideLegacyFile()
            return Self.snapshot(readContents().accounts[Self.key(account)]) ?? .none
        }
    }

    /// Keeps the snapshot for `account`, leaving every other account's as
    /// it was written.
    public func save(_ snapshot: SubscriptionSnapshot, account: UUID) throws {
        try lock.withLock {
            setAsideLegacyFile()
            var contents = readContents()
            do {
                contents.accounts[Self.key(account)] =
                    try JSONSerialization.jsonObject(with: JSONEncoder.subscription.encode(snapshot))
            } catch {
                throw SubscriptionStoreError.writeFailed(path: file.path)
            }
            try write(contents)
        }
    }

    /// The owner's notes in a set-aside file whose failed payment is `due`.
    /// An earlier build's record has no invoice id, so the whole payment
    /// record must match: plan, amount, currency, declined and pay-by days,
    /// and end of the paid period. The notes go to the first account they
    /// are asked for, which is recorded, so no other account is given them;
    /// that account may ask again. The set-aside file itself is never changed.
    public func legacyNotes(for due: SubscriptionPaymentDue, account: UUID) -> [InboxNote] {
        lock.withLock {
            setAsideLegacyFile()
            var contents = readContents()
            guard !contents.unreadable else { return [] }
            let owner = Self.key(account)
            for name in setAsideFiles() {
                guard let data = FileManager.default.contents(atPath: folder.appendingPathComponent(name).path),
                      let kept = try? JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data),
                      kept.state == .paymentDue(due), !kept.localNotes.isEmpty
                else { continue }
                if let claimant = contents.claims[name] {
                    if claimant == owner { return kept.localNotes }
                    continue
                }
                contents.claims[name] = owner
                guard (try? write(contents)) != nil else { return [] }
                return kept.localNotes
            }
            return []
        }
    }
}

/// `SubscriptionPlansStoring` on one small JSON file beside
/// `subscription-accounts.json`, mode 0600: the plan list the subscription
/// service last answered with, its features and No subscription's settings
/// included (FR-191), written in the service's own shape. A file kept before
/// plan features, with `plans` alone, still reads. It holds nothing private,
/// and it is kept outside the event log.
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
