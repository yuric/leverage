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
/// account, by its id: `{"version":3,"accounts":{"<id>":<snapshot>}}`. A
/// snapshot is given back only for its own account, so signing out, or
/// another account signing in, hides it without deleting it, with the
/// owner's payment notes. An account with no snapshot is unknown (nil), not
/// No subscription. A snapshot this build cannot read is kept as it was
/// written. A file that is not JSON of this shape is moved aside, not
/// written over; a file that is there but cannot be read at all (its
/// permissions, say) is left as it is, and nothing is saved over it.
///
/// Builds before it kept one bare snapshot, for no account, in
/// `subscription.json`. That file holds no account id, so whose it was
/// cannot be known: nothing of it is shown to any account, and the
/// subscription service supplies the state again. It is never written over
/// nor deleted: a new store moves it aside at once, unchanged, to
/// `subscription-v1.json` (or `subscription-v1-2.json` and on, when that
/// name is taken), where the owner's notes written in that build stay. The
/// public build makes its store when the app opens, before any sign-in, so
/// an earlier build run again finds no `subscription.json`, which it reads
/// as no subscription until its own read of the service.
///
/// Version 3 is written only by builds that never give anything of a
/// set-aside file to an account. Version 2 was also written by builds that
/// did (the `legacy_claims` and `legacy_owners` they recorded), so a
/// version 2 file is read through `withoutEarlierBuildsData`: what may have
/// come from a set-aside file is not shown. The next save copies the
/// version 2 file aside unchanged, to `subscription-accounts-v2.json`, and
/// writes version 3.
public final class SubscriptionStore: SubscriptionStoring, @unchecked Sendable {
    public static let fileName = "subscription-accounts.json"
    /// The file of the builds that kept one snapshot for no account.
    public static let legacyFileName = "subscription.json"
    /// Where that file is moved, unchanged.
    public static let setAsideName = "subscription-v1.json"
    /// Where a version 2 file is copied, unchanged, before version 3 replaces it.
    public static let versionTwoName = "subscription-accounts-v2.json"
    static let version = 3

    private let folder: URL
    private let file: URL
    /// Serializes this store's reads and writes; the file itself is replaced whole.
    private let lock = NSLock()

    /// `folder` is the support folder the file is kept in. An earlier
    /// build's `subscription.json` there is moved aside at once.
    public init(folder: URL) {
        self.folder = folder
        file = folder.appendingPathComponent(Self.fileName)
        lock.withLock { setAsideLegacyFile() }
    }

    private static func key(_ account: UUID) -> String { account.uuidString.lowercased() }

    /// The file as JSON objects: each account's snapshot as written. Empty
    /// when there is no file; `unreadable` when there is one that is not of
    /// this shape; `versionTwo` when it was read from a version 2 file.
    private struct Contents {
        var accounts: [String: Any] = [:]
        var unreadable = false
        var versionTwo = false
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
              let accounts = object["accounts"] as? [String: Any]
        else { return Contents(unreadable: true) }
        switch object["version"] as? Int {
        case Self.version:
            return Contents(accounts: accounts)
        case 2:
            var markers: [String: String] = [:]
            for name in ["legacy_claims", "legacy_owners"] {
                markers.merge(object[name] as? [String: String] ?? [:]) { first, _ in first }
            }
            return Contents(accounts: withoutEarlierBuildsData(accounts, markers: markers), versionTwo: true)
        default:
            return Contents(unreadable: true)
        }
    }

    /// The accounts of a version 2 file without what may have come from a
    /// set-aside file of an earlier build. `markers` names, for each
    /// set-aside file, the account an earlier build gave it to.
    ///
    /// An entry this build cannot read is kept as written. Otherwise an
    /// entry is left out when a set-aside file cannot be read, when a
    /// marker names its account for a set-aside file that is gone or cannot
    /// be read, or when, without its notes, it is a set-aside snapshot: its
    /// account's subscription is then unknown until the service answers. Of
    /// any other entry, the notes of a set-aside file, by their id, are left
    /// out; the notes written for that account stay.
    private func withoutEarlierBuildsData(_ accounts: [String: Any], markers: [String: String]) -> [String: Any] {
        var archived: [SubscriptionSnapshot] = []
        var readable: Set<String> = []
        var unreadableArchive = false
        for name in setAsideFiles() {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else {
                unreadableArchive = true
                continue
            }
            readable.insert(name)
            if let snapshot = try? JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data) {
                archived.append(snapshot)
            }
        }
        let archivedNotes = Set(archived.flatMap(\.localNotes).map(\.id))
        let archivedBare = archived.map(Self.withoutNotes)
        let suspects = Set(markers.filter { !readable.contains($0.key) }.values.map { $0.lowercased() })

        var cleaned: [String: Any] = [:]
        for (key, entry) in accounts {
            guard var snapshot = Self.snapshot(entry) else {
                cleaned[key] = entry
                continue
            }
            if unreadableArchive || suspects.contains(key.lowercased()) { continue }
            if archivedBare.contains(Self.withoutNotes(snapshot)) { continue }
            let own = snapshot.localNotes.filter { !archivedNotes.contains($0.id) }
            guard own.count != snapshot.localNotes.count else {
                cleaned[key] = entry
                continue
            }
            snapshot.localNotes = own
            guard let object = try? JSONSerialization.jsonObject(with: JSONEncoder.subscription.encode(snapshot))
            else { continue }
            cleaned[key] = object
        }
        return cleaned
    }

    private static func withoutNotes(_ snapshot: SubscriptionSnapshot) -> SubscriptionSnapshot {
        var bare = snapshot
        bare.localNotes = []
        return bare
    }

    /// Writes `contents` beside the file and moves it in, so a failed write
    /// keeps what was there. A file that could not be read is moved aside
    /// first, and a version 2 file is copied aside, unchanged.
    private func write(_ contents: Contents) throws {
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if contents.unreadable { try setAside(file, as: "subscription-accounts-unreadable") }
            if contents.versionTwo {
                try setAside(file, as: String(Self.versionTwoName.dropLast(".json".count)), copying: true)
            }
            let object: [String: Any] = ["version": Self.version, "accounts": contents.accounts]
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
                .write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            throw SubscriptionStoreError.writeFailed(path: file.path)
        }
    }

    /// Moves, or copies, `source` to the first free name of `<stem>.json`,
    /// `<stem>-2.json` and on, in the same folder: nothing is written over.
    private func setAside(_ source: URL, as stem: String, copying: Bool = false) throws {
        var number = 1
        while true {
            let name = number == 1 ? "\(stem).json" : "\(stem)-\(number).json"
            let target = folder.appendingPathComponent(name)
            do {
                if copying {
                    try FileManager.default.copyItem(at: source, to: target)
                } else {
                    try FileManager.default.moveItem(at: source, to: target)
                }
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

    /// The names of the earlier build's files set aside in the folder.
    private func setAsideFiles() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { name in
            name == Self.setAsideName || (name.hasPrefix(Self.setAsideStem + "-") && name.hasSuffix(".json")
                && Int(name.dropFirst(Self.setAsideStem.count + 1).dropLast(".json".count)) != nil)
        }
    }

    private static func snapshot(_ entry: Any?) -> SubscriptionSnapshot? {
        guard let entry, JSONSerialization.isValidJSONObject(entry),
              let data = try? JSONSerialization.data(withJSONObject: entry) else { return nil }
        return try? JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data)
    }

    /// The snapshot kept for `account`. Nil when there is none, or the file
    /// cannot be read: the subscription is unknown.
    public func kept(account: UUID) -> SubscriptionSnapshot? {
        lock.withLock {
            setAsideLegacyFile()
            guard let contents = try? readContents(), !contents.unreadable else { return nil }
            return Self.snapshot(contents.accounts[Self.key(account)])
        }
    }

    /// Keeps the snapshot for `account`, with the notes already kept for it
    /// on the same failed payment, leaving every other account's as it was
    /// written; answers what it kept, and whether the account already held
    /// that failed payment. A file that cannot be read is not written over.
    public func keep(_ snapshot: SubscriptionSnapshot, account: UUID) throws -> SubscriptionKept {
        try lock.withLock {
            setAsideLegacyFile()
            var contents = try readContents()
            let kept = SubscriptionKept.keeping(snapshot, over: Self.snapshot(contents.accounts[Self.key(account)]))
            do {
                contents.accounts[Self.key(account)] =
                    try JSONSerialization.jsonObject(with: JSONEncoder.subscription.encode(kept.snapshot))
            } catch {
                throw SubscriptionStoreError.writeFailed(path: file.path)
            }
            try write(contents)
            return kept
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
