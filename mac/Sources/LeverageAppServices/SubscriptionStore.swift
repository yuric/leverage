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
/// kept again.
///
/// No write replaces what it could not read. The file is read as a tree
/// of JSON values, and each part of the account being saved is either
/// decoded whole or kept as the value it was written as (`Contents.take`):
/// its snapshot, its `earlier` list, each payment of that list, its
/// `undecided` payment, and so the notes inside any of them. A part that
/// is there and cannot be decoded, whatever is wrong with it (a field this
/// build cannot read, a value of another type), is never taken for one
/// that is missing. Before the first write after it is found, the whole
/// file is copied, bytes unchanged, to
/// `subscription-accounts-v3-unreadable-entry.json` (or `-2` and on), and
/// the part moves, as it was written, to the account's list under
/// `unreadable`, where every later write carries it. The notes that can
/// be read from it on their own are given to the next failed payment kept
/// for that account, once. The same holds for an `undecided` or `earlier`
/// section that is not an object, kept under `unreadable.file`, and a key
/// of the file this build does not know is written back as it was.
/// Another account's parts are never rewritten, readable or not.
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
/// The question goes where its payment goes: when another state is kept
/// over that payment, it moves to `earlier` with its question, and
/// brings it back when it is kept again.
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

    /// The file as a tree of JSON values: each account's snapshot as
    /// written, the failed payments whose announcement is undecided, the
    /// payments held before, and what was there that could not be decoded.
    /// Empty when there is no file; `unreadable` when there is one that is
    /// not of this shape.
    private struct Contents {
        var accounts: [String: Any] = [:]
        var undecided: [String: Any] = [:]
        /// Per account, the failed payments held before the one kept now,
        /// with their notes.
        var earlier: [String: Any] = [:]
        /// Per account, and under `file` for a whole section, the parts
        /// that were there and could not be decoded, each as it was
        /// written: `{"part": <which>, "value": <as written>}`.
        var kept: [String: Any] = [:]
        /// The file's other keys, which this build does not know.
        var unknown: [String: Any] = [:]
        var unreadable = false
        /// A part was found that could not be decoded, since the file was
        /// read: the file is copied before it is written.
        var damaged = false
        /// The `undecided` section could not be read at all.
        var questionsUnread = false

        /// Keeps `raw`, a part that is there and was not decoded, as it
        /// was written, in `key`'s list.
        mutating func keepAsWritten(_ raw: Any, part: String, of key: String) {
            var list: [Any]
            switch kept[key] {
            case nil: list = []
            case let array as [Any]: list = array
            case let other?: list = [[SubscriptionStore.partKey: SubscriptionStore.unreadableKey, SubscriptionStore.valueKey: other]]
            }
            list.append([SubscriptionStore.partKey: part, SubscriptionStore.valueKey: raw])
            kept[key] = list
            damaged = true
        }

        /// What the file holds for one account, decoded.
        struct Account {
            var snapshot: SubscriptionSnapshot?
            var earlier: [SubscriptionEarlierPayment] = []
            var question: SubscriptionPaymentDue?
            /// A question was kept that cannot be read.
            var questionUnread = false
        }

        /// The one decoding of an account's parts: each is decoded whole,
        /// or leaves its place for the account's list of parts kept as
        /// written. Nothing that is there is answered as missing.
        mutating func take(_ key: String) -> Account {
            var account = Account(questionUnread: questionsUnread)
            if let raw = accounts[key] {
                if let snapshot = SubscriptionStore.snapshot(raw) {
                    account.snapshot = snapshot
                } else {
                    keepAsWritten(raw, part: "snapshot", of: key)
                    accounts[key] = nil
                }
            }
            if let raw = earlier[key] {
                if let list = raw as? [Any] {
                    for entry in list {
                        if let payment = SubscriptionStore.earlierPayment(entry) {
                            account.earlier.append(payment)
                        } else {
                            keepAsWritten(entry, part: "earlier_payment", of: key)
                        }
                    }
                } else {
                    keepAsWritten(raw, part: "earlier", of: key)
                }
                earlier[key] = nil
            }
            if let raw = undecided[key] {
                if let payment = SubscriptionStore.payment(raw) {
                    account.question = payment
                } else {
                    keepAsWritten(raw, part: "undecided", of: key)
                    account.questionUnread = true
                }
                undecided[key] = nil
            }
            return account
        }
    }

    static let unreadableKey = "unreadable"
    static let fileKey = "file"
    static let partKey = "part"
    static let valueKey = "value"
    static let carriedKey = "notes_carried"
    static let unreadableEntryName = "subscription-accounts-v3-unreadable-entry.json"
    private static let sections = ["version", "accounts", "undecided", "earlier", unreadableKey]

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
        var contents = Contents(accounts: accounts)
        contents.unknown = object.filter { !Self.sections.contains($0.key) }
        // A section that is there and is not an object is kept as written.
        if let raw = object[Self.unreadableKey] {
            if let kept = raw as? [String: Any] {
                contents.kept = kept
            } else {
                contents.keepAsWritten(raw, part: Self.unreadableKey, of: Self.fileKey)
            }
        }
        if let raw = object["undecided"] {
            if let undecided = raw as? [String: Any] {
                contents.undecided = undecided
            } else {
                contents.keepAsWritten(raw, part: "undecided", of: Self.fileKey)
                contents.questionsUnread = true
            }
        }
        if let raw = object["earlier"] {
            if let earlier = raw as? [String: Any] {
                contents.earlier = earlier
            } else {
                contents.keepAsWritten(raw, part: "earlier", of: Self.fileKey)
            }
        }
        return contents
    }

    /// Writes `contents` beside the file and moves it in, so a failed write
    /// keeps what was there. A file that could not be read is moved aside
    /// first.
    private func write(_ contents: Contents) throws {
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if contents.unreadable { try setAside(file, as: "subscription-accounts-unreadable") }
            var object = contents.unknown
            object["version"] = Self.version
            object["accounts"] = contents.accounts
            if !contents.undecided.isEmpty { object["undecided"] = contents.undecided }
            if !contents.earlier.isEmpty { object["earlier"] = contents.earlier }
            if !contents.kept.isEmpty { object[Self.unreadableKey] = contents.kept }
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

    /// An account's snapshot as the file keeps it, when it is one this
    /// store could have written: it decodes, and what it holds agrees with
    /// its status. A failed payment's details and the owner's notes are
    /// written only with the status of a failed payment, so an entry that
    /// holds either under another status is not one whose status can be
    /// believed: it is not readable, and is kept as written like any part
    /// that cannot be decoded, never replaced by what its status says.
    private static func snapshot(_ entry: Any?) -> SubscriptionSnapshot? {
        guard let entry, JSONSerialization.isValidJSONObject(entry),
              let data = try? JSONSerialization.data(withJSONObject: entry),
              let snapshot = try? JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data) else { return nil }
        if snapshot.paymentDue == nil {
            guard snapshot.localNotes.isEmpty, (entry as? [String: Any])?["payment_due"] == nil else { return nil }
        }
        return snapshot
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
            let key = Self.key(account)
            guard let contents = try? readContents(), !contents.unreadable,
                  let snapshot = Self.snapshot(contents.accounts[key]) else { return nil }
            // A question that is there and cannot be read is still a
            // question, of the failed payment kept.
            let unread = contents.questionsUnread || (contents.undecided[key] != nil && Self.payment(contents.undecided[key]) == nil)
            return SubscriptionHeld(
                snapshot: snapshot, undecided: unread ? snapshot.paymentDue : Self.payment(contents.undecided[key]))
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
            var held = contents.take(key)
            var incoming = snapshot
            if incoming.paymentDue != nil {
                // Notes read on their own from a part that could not be
                // decoded go to this failed payment, once.
                var parts = contents.kept[key] as? [Any] ?? []
                for index in parts.indices {
                    guard var part = parts[index] as? [String: Any], let raw = part[Self.valueKey],
                          part[Self.carriedKey] as? Bool != true else { continue }
                    let have = Set(incoming.localNotes.map(\.id))
                    incoming.localNotes = Self.notes(in: raw).filter { !have.contains($0.id) } + incoming.localNotes
                    part[Self.carriedKey] = true
                    parts[index] = part
                }
                if !parts.isEmpty { contents.kept[key] = parts }
            }
            // A question that was there and cannot be read is a question
            // of the failed payment held, and goes where that payment goes.
            let outgoing = held.question ?? (held.questionUnread ? held.snapshot?.paymentDue : nil)
            let kept = SubscriptionKept.keeping(incoming, over: held.snapshot, earlier: &held.earlier, question: outgoing)
            // The question this payment is kept with: its own, the one it
            // took to the history and brings back, or one that was there
            // and cannot be read.
            var question = held.question
            if let due = snapshot.paymentDue, kept.undecided || held.questionUnread { question = due }
            let news = news(of: snapshot, heldHere: kept.news == .known, question: question)
            if news == .unknown, case .paymentDue(let due) = snapshot.state { contents.undecided[key] = Self.object(due) }
            guard let object = Self.object(kept.snapshot) else { throw SubscriptionStoreError.writeFailed(path: file.path) }
            contents.accounts[key] = object
            let list = held.earlier.compactMap(Self.object)
            guard list.count == held.earlier.count else { throw SubscriptionStoreError.writeFailed(path: file.path) }
            contents.earlier[key] = list.isEmpty ? nil : list
            // What could not be decoded is in the copy before anything
            // is written in its place.
            if contents.damaged { try preserveFile() }
            try write(contents)
            return SubscriptionKept(snapshot: kept.snapshot, news: news)
        }
    }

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

    /// The notes in a part as written, each read on its own, wherever the
    /// part holds them: a snapshot's `local_notes`, an earlier payment's
    /// `notes`, or those of each element of a list. One that cannot be
    /// read is left out, and is still in the part.
    private static func notes(in raw: Any) -> [InboxNote] {
        if let list = raw as? [Any] { return list.flatMap(notes(in:)) }
        guard let object = raw as? [String: Any], object[carriedKey] as? Bool != true else { return [] }
        var found: [InboxNote] = []
        for key in ["local_notes", "notes"] {
            for note in object[key] as? [Any] ?? [] {
                guard JSONSerialization.isValidJSONObject(note),
                      let data = try? JSONSerialization.data(withJSONObject: note),
                      let read = try? JSONDecoder.subscription.decode(InboxNote.self, from: data) else { continue }
                found.append(read)
            }
        }
        // A list of payments, or an entry an earlier source build wrapped.
        for key in ["earlier", "unreadable_entry"] {
            if let inner = object[key] { found += notes(in: inner) }
        }
        return found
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
