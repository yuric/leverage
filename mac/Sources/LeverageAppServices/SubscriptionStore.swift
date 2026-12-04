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
/// The file, `subscription-accounts-v3.json`, keeps one snapshot per hosted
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
/// No released build wrote `subscription-accounts.json`, the version 2
/// file of source builds between the releases. Nothing of it is read: a
/// new store moves it aside at once, unchanged, to
/// `subscription-accounts-v2-original.json`, a name no build reads, and
/// carries on as if there were none.
///
/// No write drops a note. The owner's notes on a failed payment exist in
/// this file alone, so `keep` carries them itself, whatever the caller
/// passes: on the same failed payment they stay in the snapshot; when the
/// snapshot kept is another payment or none, they move with their payment
/// to the account's `earlier` list, and come back when that payment is
/// kept again. An entry of the account that cannot be decoded (one field
/// this build cannot read) is never replaced by less: the whole file is
/// first copied, unchanged, to `subscription-accounts-v3-unreadable-entry.json`
/// (or `-2` and on), the entry stays in `earlier` as it was written, and
/// the notes that can be read from it on their own are given to the next
/// failed payment kept for that account.
///
/// A failed payment is announced once (FR-018), so `keep` says what the
/// history holds of it (`PaymentNews`): this file for the account, and the
/// set-aside files, in which a released build kept the payment it
/// announced. A set-aside file names no account, so nothing of it is
/// shown, but a payment it holds was announced on this Mac and is not
/// announced again. While a set-aside file cannot be listed, read or
/// decoded, a failed payment not kept here is neither known nor new: it
/// is kept with its question (`undecided`), and the first save for that
/// account that can read them, a note's included, answers it.
public final class SubscriptionStore: SubscriptionStoring, @unchecked Sendable {
    public static let fileName = "subscription-accounts-v3.json"
    /// The file of the builds that kept one snapshot for no account.
    public static let legacyFileName = "subscription.json"
    /// Where that file is moved, unchanged.
    public static let setAsideName = "subscription-v1.json"
    /// The version 2 file of source builds between the releases: moved
    /// aside, never read.
    public static let versionTwoName = "subscription-accounts.json"
    /// Where the version 2 file is moved, unchanged.
    public static let versionTwoOriginalName = "subscription-accounts-v2-original.json"
    static let version = 3

    private let folder: URL
    private let file: URL
    /// Serializes this store's reads and writes; the file itself is replaced whole.
    private let lock = NSLock()

    /// `folder` is the support folder the file is kept in. An earlier
    /// build's `subscription.json` or `subscription-accounts.json` there is
    /// moved aside at once.
    public init(folder: URL) {
        self.folder = folder
        file = folder.appendingPathComponent(Self.fileName)
        lock.withLock { setAsideEarlierFiles() }
    }

    private static func key(_ account: UUID) -> String { account.uuidString.lowercased() }

    /// The file as JSON objects: each account's snapshot as written, and
    /// the failed payments whose announcement is undecided. Empty when
    /// there is no file; `unreadable` when there is one that is not of this
    /// shape.
    private struct Contents {
        var accounts: [String: Any] = [:]
        var undecided: [String: Any] = [:]
        /// Per account, the failed payments held before the one kept now,
        /// with their notes, and entries that could not be decoded.
        var earlier: [String: Any] = [:]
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
        return Contents(
            accounts: accounts, undecided: object["undecided"] as? [String: Any] ?? [:],
            earlier: object["earlier"] as? [String: Any] ?? [:])
    }

    /// Writes `contents` beside the file and moves it in, so a failed write
    /// keeps what was there. A file that could not be read is moved aside
    /// first.
    private func write(_ contents: Contents) throws {
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if contents.unreadable { try setAside(file, as: "subscription-accounts-unreadable") }
            var object: [String: Any] = ["version": Self.version, "accounts": contents.accounts]
            if !contents.undecided.isEmpty { object["undecided"] = contents.undecided }
            if !contents.earlier.isEmpty { object["earlier"] = contents.earlier }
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
    private static var versionTwoStem: String { String(versionTwoOriginalName.dropLast(".json".count)) }

    /// An earlier build's files, when there are any, are moved aside
    /// unchanged. One that cannot be moved stays where it is: the released
    /// build's is still never read as any account's, and the version 2 file
    /// is never read at all.
    private func setAsideEarlierFiles() {
        for (name, stem) in [(Self.legacyFileName, Self.setAsideStem), (Self.versionTwoName, Self.versionTwoStem)] {
            let earlier = folder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: earlier.path) else { continue }
            try? setAside(earlier, as: stem)
        }
    }

    /// The names of the released build's files set aside in the folder;
    /// throws when the folder cannot be listed.
    private func setAsideFiles() throws -> [String] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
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

    private static func object(_ snapshot: SubscriptionSnapshot) -> Any? {
        try? JSONSerialization.jsonObject(with: JSONEncoder.subscription.encode(snapshot))
    }

    /// A failed payment as the file keeps it under `undecided`.
    private static func payment(_ entry: Any?) -> SubscriptionPaymentDue? {
        guard let entry, JSONSerialization.isValidJSONObject(entry),
              let data = try? JSONSerialization.data(withJSONObject: entry) else { return nil }
        return try? JSONDecoder.subscription.decode(SubscriptionPaymentDue.self, from: data)
    }

    private static func object(_ payment: SubscriptionPaymentDue) -> Any? {
        try? JSONSerialization.jsonObject(with: JSONEncoder.subscription.encode(payment))
    }

    /// The snapshot kept for `account`. Nil when there is none, or the file
    /// cannot be read: the subscription is unknown.
    public func kept(account: UUID) -> SubscriptionSnapshot? { held(account: account)?.snapshot }

    public func undecidedPayment(account: UUID) -> SubscriptionPaymentDue? { held(account: account)?.undecided }

    /// The snapshot and the undecided failed payment kept for `account`,
    /// from one read of the file.
    public func held(account: UUID) -> SubscriptionHeld? {
        lock.withLock {
            setAsideEarlierFiles()
            guard let contents = try? readContents(), !contents.unreadable,
                  let snapshot = Self.snapshot(contents.accounts[Self.key(account)]) else { return nil }
            return SubscriptionHeld(snapshot: snapshot, undecided: Self.payment(contents.undecided[Self.key(account)]))
        }
    }

    /// Keeps the snapshot for `account`, with the notes already kept for it
    /// on the same failed payment, leaving every other account's as it was
    /// written; answers what it kept, and what the history says of its
    /// failed payment (`news`). A file that cannot be read is not written
    /// over.
    public func keep(_ snapshot: SubscriptionSnapshot, account: UUID) throws -> SubscriptionKept {
        try lock.withLock {
            setAsideEarlierFiles()
            let key = Self.key(account)
            var contents = try readContents()
            let written = contents.accounts[key]
            let previous = Self.snapshot(written)
            // The account's earlier payments, and what of that list this
            // build cannot decode, which is written back as it was.
            var earlier: [SubscriptionEarlierPayment] = []
            var opaque: [Any] = []
            for entry in contents.earlier[key] as? [Any] ?? [] {
                if let payment = Self.earlierPayment(entry) { earlier.append(payment) } else { opaque.append(entry) }
            }
            // An entry that cannot be decoded is not replaced by less.
            if let written, previous == nil {
                try preserveFile()
                opaque.append([Self.unreadableEntryKey: written])
            }
            var incoming = snapshot
            if incoming.paymentDue != nil {
                // Notes read on their own from an entry that still cannot
                // be decoded go to this failed payment, once.
                for index in opaque.indices {
                    guard var entry = opaque[index] as? [String: Any], let raw = entry[Self.unreadableEntryKey],
                          entry[Self.carriedKey] as? Bool != true else { continue }
                    let have = Set(incoming.localNotes.map(\.id))
                    incoming.localNotes = Self.notes(in: raw).filter { !have.contains($0.id) } + incoming.localNotes
                    entry[Self.carriedKey] = true
                    opaque[index] = entry
                }
            }
            let kept = SubscriptionKept.keeping(incoming, over: previous, earlier: &earlier)
            let news = news(of: snapshot, heldHere: kept.news == .known, question: Self.payment(contents.undecided[key]))
            contents.undecided[key] = nil
            if news == .unknown, case .paymentDue(let due) = snapshot.state { contents.undecided[key] = Self.object(due) }
            guard let object = Self.object(kept.snapshot) else { throw SubscriptionStoreError.writeFailed(path: file.path) }
            contents.accounts[key] = object
            let list = opaque + earlier.compactMap(Self.object)
            contents.earlier[key] = list.isEmpty ? nil : list
            try write(contents)
            return SubscriptionKept(snapshot: kept.snapshot, news: news)
        }
    }

    static let unreadableEntryKey = "unreadable_entry"
    static let carriedKey = "notes_carried"
    static let unreadableEntryName = "subscription-accounts-v3-unreadable-entry.json"

    /// Copies the file as it is, bytes unchanged, to the first free name of
    /// `subscription-accounts-v3-unreadable-entry.json`, `-2` and on.
    private func preserveFile() throws {
        let stem = String(Self.unreadableEntryName.dropLast(".json".count))
        var number = 1
        while true {
            let name = number == 1 ? "\(stem).json" : "\(stem)-\(number).json"
            do {
                try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(name))
                return
            } catch CocoaError.fileWriteFileExists {
                number += 1
            } catch {
                throw SubscriptionStoreError.writeFailed(path: folder.appendingPathComponent(name).path)
            }
        }
    }

    private static func earlierPayment(_ entry: Any) -> SubscriptionEarlierPayment? {
        guard JSONSerialization.isValidJSONObject(entry),
              let data = try? JSONSerialization.data(withJSONObject: entry) else { return nil }
        return try? JSONDecoder.subscription.decode(SubscriptionEarlierPayment.self, from: data)
    }

    private static func object(_ payment: SubscriptionEarlierPayment) -> Any? {
        try? JSONSerialization.jsonObject(with: JSONEncoder.subscription.encode(payment))
    }

    /// The notes of an entry as written, each read on its own: one that
    /// cannot be read is left out, and is still in the entry.
    private static func notes(in entry: Any) -> [InboxNote] {
        guard let written = (entry as? [String: Any])?["local_notes"] as? [Any] else { return [] }
        return written.compactMap { note in
            guard JSONSerialization.isValidJSONObject(note),
                  let data = try? JSONSerialization.data(withJSONObject: note) else { return nil }
            return try? JSONDecoder.subscription.decode(InboxNote.self, from: data)
        }
    }

    /// What the history says of the failed payment in `snapshot`.
    /// `heldHere` is whether this file already holds it for the account,
    /// and `question` the payment this file keeps for it as undecided.
    ///
    /// A payment this file holds with no question is known. Otherwise the
    /// set-aside files answer: one of them holds the payment (known), or
    /// none does (new). While they cannot all be listed, read and decoded,
    /// the answer is unknown, and the question is kept: a file that cannot
    /// be read is never taken for one that holds nothing.
    private func news(of snapshot: SubscriptionSnapshot, heldHere: Bool, question: SubscriptionPaymentDue?) -> PaymentNews {
        guard case .paymentDue(let due) = snapshot.state else { return .known }
        if heldHere, question.map(due.isSamePayment) != true { return .known }
        guard let setAside = setAsideSnapshots() else { return .unknown }
        return setAside.contains(where: snapshot.holdsPayment) ? .known : .new
    }

    /// The snapshots of the released build's files, set aside or not yet
    /// moved; nil when the folder cannot be listed or one of them cannot be
    /// read or decoded.
    private func setAsideSnapshots() -> [SubscriptionSnapshot]? {
        guard var names = try? setAsideFiles() else { return nil }
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.legacyFileName).path) {
            names.append(Self.legacyFileName)
        }
        var snapshots: [SubscriptionSnapshot] = []
        for name in names {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let snapshot = try? JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data)
            else { return nil }
            snapshots.append(snapshot)
        }
        return snapshots
    }
}

/// `SubscriptionPlansStoring` on one small JSON file beside
/// `subscription-accounts-v3.json`, mode 0600: the plan list the subscription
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
