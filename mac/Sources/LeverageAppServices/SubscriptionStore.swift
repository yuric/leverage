import Foundation
import LeverageKit

public enum SubscriptionStoreError: Error, Equatable, Sendable {
    /// The file could not be written; its path.
    case writeFailed(path: String)
    /// The file is there but could not be read, so nothing is written over
    /// it; its path.
    case readFailed(path: String)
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
/// owner's payment notes. An account with no snapshot is unknown (nil), not
/// No subscription. A snapshot this build cannot read is kept as it was
/// written. A file that is not JSON of this shape is moved aside, not
/// written over; a file that is there but cannot be read at all (its
/// permissions, say) is left as it is, and nothing is saved over it.
///
/// Builds before it kept one bare snapshot, for no account, in
/// `subscription.json`. That file is never written over: it is moved aside,
/// unchanged, to `subscription-v1.json` (or `subscription-v1-2.json` and on,
/// when that name is taken). The app moves it when it opens, before any
/// sign-in, with the hosted account its stored lease names: the account
/// this workspace was linked to before this build ran
/// (`setAsideEarlierBuild`). That account is recorded as the file's owner
/// under `legacy_owners`, and only it is given the file: its snapshot until
/// the service answers, and its notes on a failed payment (`legacyNotes`).
/// Matching payment fields are never taken as evidence of an owner. With no
/// lease, or when the file is moved by any other read, it has no owner and
/// nothing of it is ever shown. An earlier build run again finds no
/// `subscription.json`, which it reads as no subscription until its own
/// read of the service.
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

    /// The file as JSON objects: each account's snapshot as written, and the
    /// owner of each set-aside file that has one. Empty when there is no
    /// file; `unreadable` when there is one that is not of this shape.
    private struct Contents {
        var accounts: [String: Any] = [:]
        var owners: [String: String] = [:]
        var unreadable = false
    }

    /// Only a missing file reads as empty: any other failure to read it is
    /// thrown, so that nothing is written over a file that may hold every
    /// account's snapshot.
    private func readContents() throws -> Contents {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return Contents()
        } catch {
            throw SubscriptionStoreError.readFailed(path: file.path)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["version"] as? Int == Self.version,
              let accounts = object["accounts"] as? [String: Any]
        else { return Contents(unreadable: true) }
        return Contents(accounts: accounts, owners: object["legacy_owners"] as? [String: String] ?? [:])
    }

    /// Writes `contents` beside the file and moves it in, so a failed write
    /// keeps what was there. A file that could not be read is moved aside first.
    private func write(_ contents: Contents) throws {
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if contents.unreadable { _ = try setAside(file, as: "subscription-accounts-unreadable") }
            var object: [String: Any] = ["version": Self.version, "accounts": contents.accounts]
            if !contents.owners.isEmpty { object["legacy_owners"] = contents.owners }
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
                .write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            throw SubscriptionStoreError.writeFailed(path: file.path)
        }
    }

    /// Moves `source` to the first free name of `<stem>.json`,
    /// `<stem>-2.json` and on, in the same folder: nothing is written over.
    /// Answers the name it took.
    private func setAside(_ source: URL, as stem: String) throws -> String {
        var number = 1
        while true {
            let name = number == 1 ? "\(stem).json" : "\(stem)-\(number).json"
            do {
                try FileManager.default.moveItem(at: source, to: folder.appendingPathComponent(name))
                return name
            } catch CocoaError.fileWriteFileExists {
                number += 1
            }
        }
    }

    private static var setAsideStem: String { String(setAsideName.dropLast(".json".count)) }

    /// An earlier build's file, when there is one, is moved aside unchanged,
    /// and `owner`, when given, is recorded as its owner. One that cannot be
    /// moved stays where it is, and is still never read as any account's.
    /// It is moved only while the file of accounts can be read, and an
    /// owner that cannot then be recorded leaves it with none.
    private func setAsideLegacyFile(owner: UUID? = nil) {
        let legacy = folder.appendingPathComponent(Self.legacyFileName)
        guard FileManager.default.fileExists(atPath: legacy.path),
              var contents = try? readContents(),
              let name = try? setAside(legacy, as: Self.setAsideStem),
              let owner else { return }
        contents.owners[name] = Self.key(owner)
        try? write(contents)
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

    /// The snapshots of the set-aside files whose recorded owner is
    /// `account`, in the order they were set aside.
    private func earlierSnapshots(of account: UUID, in contents: Contents) -> [SubscriptionSnapshot] {
        let owner = Self.key(account)
        return setAsideFiles().compactMap { name in
            guard contents.owners[name] == owner,
                  let data = FileManager.default.contents(atPath: folder.appendingPathComponent(name).path)
            else { return nil }
            return try? JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data)
        }
    }

    /// The notes of `snapshots` on the failed payment `due`, each note once,
    /// by its id, in the order they were set aside.
    private static func notes(on due: SubscriptionPaymentDue, in snapshots: [SubscriptionSnapshot]) -> [InboxNote] {
        var seen: Set<UUID> = []
        return snapshots.filter { $0.state == .paymentDue(due) }
            .flatMap(\.localNotes)
            .filter { seen.insert($0.id).inserted }
    }

    private static func snapshot(_ entry: Any?) -> SubscriptionSnapshot? {
        guard let entry, JSONSerialization.isValidJSONObject(entry),
              let data = try? JSONSerialization.data(withJSONObject: entry) else { return nil }
        return try? JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data)
    }

    /// The snapshot kept for `account`. With none, the latest set-aside file
    /// of an earlier build that `account` owns, with its notes on that
    /// payment from every such file. Nil when there is neither, or the file
    /// cannot be read: the subscription is unknown.
    public func kept(account: UUID) -> SubscriptionSnapshot? {
        lock.withLock {
            setAsideLegacyFile()
            guard let contents = try? readContents(), !contents.unreadable else { return nil }
            if let entry = contents.accounts[Self.key(account)] { return Self.snapshot(entry) }
            let earlier = earlierSnapshots(of: account, in: contents)
            guard var latest = earlier.last else { return nil }
            if case .paymentDue(let due) = latest.state { latest.localNotes = Self.notes(on: due, in: earlier) }
            return latest
        }
    }

    public func setAsideEarlierBuild(linkedTo account: UUID?) {
        lock.withLock { setAsideLegacyFile(owner: account) }
    }

    /// Keeps the snapshot for `account`, leaving every other account's as
    /// it was written. A file that cannot be read is not written over.
    public func save(_ snapshot: SubscriptionSnapshot, account: UUID) throws {
        try lock.withLock {
            setAsideLegacyFile()
            var contents = try readContents()
            do {
                contents.accounts[Self.key(account)] =
                    try JSONSerialization.jsonObject(with: JSONEncoder.subscription.encode(snapshot))
            } catch {
                throw SubscriptionStoreError.writeFailed(path: file.path)
            }
            try write(contents)
        }
    }

    /// The owner's notes on the failed payment `due` in the set-aside files
    /// whose recorded owner is `account`, each once, by note id. The
    /// set-aside files themselves are never changed.
    public func legacyNotes(for due: SubscriptionPaymentDue, account: UUID) -> [InboxNote] {
        lock.withLock {
            setAsideLegacyFile()
            guard let contents = try? readContents(), !contents.unreadable else { return [] }
            return Self.notes(on: due, in: earlierSnapshots(of: account, in: contents))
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
