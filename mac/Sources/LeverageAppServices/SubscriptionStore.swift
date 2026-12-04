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
/// The builds between kept version 2 in `subscription-accounts.json`, and
/// some of them gave a set-aside file's snapshot and notes to an account
/// (the `legacy_claims` and `legacy_owners` they recorded, which a later
/// one of them dropped again). Nothing in that file says which entry its
/// account wrote, so a new store moves it aside at once too, unchanged, to
/// `subscription-accounts-v2-original.json`, a name no earlier build
/// reads, and shows nothing of it: the subscription service supplies each
/// account's state again. Version 2 is read from there and taken in once,
/// by the first save after the file and every set-aside file can be
/// listed, read and decoded (`VersionTwo`). Taken in, every entry is kept
/// apart (`withheld`), without the notes that are a set-aside file's by
/// their id, and the notes left are given to its account only when the
/// service answers that same failed payment for that account. This build
/// writes nothing to `subscription-accounts.json` and never reads that
/// path: what an earlier build writes there after version 2 was moved
/// aside is not taken in (docs/DEPLOY.md).
///
/// A failed payment is announced once (FR-018), so `keep` says what the
/// account's history holds of it (`PaymentNews`): this file, the account's
/// entry in version 2, and the set-aside files, in which an earlier build
/// kept the payment it announced. A set-aside file names no account, so
/// nothing of it is shown, but a payment it holds was announced on this
/// Mac and is not announced again. While version 2 or a set-aside file
/// cannot be read, a failed payment not kept here is neither known nor
/// new: it is kept with its question and what the question waits for
/// (`undecided`), and the first save for that account that can read them,
/// a note's included, answers it.
public final class SubscriptionStore: SubscriptionStoring, @unchecked Sendable {
    public static let fileName = "subscription-accounts-v3.json"
    /// The file of the builds that kept one snapshot for no account.
    public static let legacyFileName = "subscription.json"
    /// Where that file is moved, unchanged.
    public static let setAsideName = "subscription-v1.json"
    /// The version 2 file of the builds before: moved aside, never written.
    public static let versionTwoName = "subscription-accounts.json"
    /// Where the version 2 file is moved, unchanged, and read from.
    public static let versionTwoOriginalName = "subscription-accounts-v2-original.json"
    static let version = 3

    private let folder: URL
    private let file: URL
    /// Serializes this store's reads and writes; the file itself is replaced whole.
    private let lock = NSLock()

    /// `folder` is the support folder the file is kept in. An earlier
    /// build's `subscription.json` there, and a version 2 file not yet
    /// taken in, are moved aside at once.
    public init(folder: URL) {
        self.folder = folder
        file = folder.appendingPathComponent(Self.fileName)
        lock.withLock {
            setAsideLegacyFile()
            if let contents = try? readContents(), !contents.unreadable { setAsideVersionTwo(unless: contents.tookVersionTwo) }
        }
    }

    private static func key(_ account: UUID) -> String { account.uuidString.lowercased() }

    /// The file as JSON objects: each account's snapshot as written, the
    /// snapshots kept apart for the notes their account wrote on them, the
    /// failed payments whose announcement is undecided, and whether version
    /// 2 was taken in. Empty when there is no file; `unreadable` when there
    /// is one that is not of this shape.
    private struct Contents {
        var accounts: [String: Any] = [:]
        var withheld: [String: [Any]] = [:]
        var undecided: [String: Any] = [:]
        var tookVersionTwo = false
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
            accounts: accounts, withheld: object["withheld"] as? [String: [Any]] ?? [:],
            undecided: object["undecided"] as? [String: Any] ?? [:],
            tookVersionTwo: object["took_version_2"] as? Bool ?? false)
    }

    /// What the version 2 file, moved aside, holds for this build.
    private struct VersionTwo {
        enum Provenance {
            /// No version 2 file: nothing to take in.
            case nothing
            /// It cannot be checked now: the file, the folder's listing or
            /// a set-aside file cannot be read, a set-aside file cannot be
            /// decoded, or the file could not be moved aside. Nothing of
            /// it is shown or taken in.
            case unknown
            /// Its entries, without the notes of a set-aside file: kept
            /// apart, each for its account.
            case checked(withheld: [String: SubscriptionSnapshot])
        }

        /// What it holds of one account, whatever its provenance: the
        /// account's history before this build.
        enum History {
            /// The file was read and has nothing of the account.
            case none
            case entry(SubscriptionSnapshot)
            /// The file, or the account's entry, cannot be read.
            case unreadable
            /// There is no file.
            case missing
        }

        var provenance: Provenance
        /// Its entries as read, by account; nil when the file cannot be read.
        var entries: [String: Any]?
        var missing = false

        func history(of key: String) -> History {
            if missing { return .missing }
            guard let entries else { return .unreadable }
            guard let entry = entries[key] else { return .none }
            return SubscriptionStore.snapshot(entry).map(History.entry) ?? .unreadable
        }
    }

    private func readVersionTwo() -> VersionTwo {
        let original = folder.appendingPathComponent(Self.versionTwoOriginalName)
        let data: Data
        do {
            data = try Data(contentsOf: original)
        } catch CocoaError.fileReadNoSuchFile {
            // One still at its own path could not be moved aside: unknown.
            let waiting = FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.versionTwoName).path)
            return waiting ? VersionTwo(provenance: .unknown) : VersionTwo(provenance: .nothing, missing: true)
        } catch {
            return VersionTwo(provenance: .unknown)
        }
        // A file that is not JSON, a truncated one say, cannot be read: it
        // is asked again once it is repaired. JSON that is not version 2
        // holds no account's history.
        guard let parsed = try? JSONSerialization.jsonObject(with: data) else { return VersionTwo(provenance: .unknown) }
        guard let object = parsed as? [String: Any],
              object["version"] as? Int == 2, let accounts = object["accounts"] as? [String: Any]
        else { return VersionTwo(provenance: .nothing, entries: [:]) }
        let entries = accounts.compactMapValues(Self.snapshot)
        var markers: [String: String] = [:]
        for name in ["legacy_claims", "legacy_owners"] {
            markers.merge(object[name] as? [String: String] ?? [:]) { first, _ in first }
        }
        guard let names = try? setAsideFiles() else { return VersionTwo(provenance: .unknown, entries: accounts) }
        var archived: [SubscriptionSnapshot] = []
        for name in names {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let snapshot = try? JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data)
            else { return VersionTwo(provenance: .unknown, entries: accounts) }
            archived.append(snapshot)
        }
        let gone = Set(markers.filter { !names.contains($0.key) }.values)
        return VersionTwo(provenance: checked(entries, archived: archived, gone: gone), entries: accounts)
    }

    /// The entries of a version 2 file checked against every set-aside
    /// file. Nothing in the file says which entry its account wrote and
    /// which an earlier build gave it from a set-aside file, so none is
    /// shown: each is kept apart, without the notes that are a set-aside
    /// file's by their id. An entry is left out when a marker names its
    /// account for a set-aside file that is gone, and one this build
    /// cannot read is not taken in.
    private func checked(
        _ entries: [String: SubscriptionSnapshot], archived: [SubscriptionSnapshot], gone: Set<String>
    ) -> VersionTwo.Provenance {
        let archivedNotes = Set(archived.flatMap(\.localNotes).map(\.id))
        let gone = Set(gone.map { $0.lowercased() })
        var withheld: [String: SubscriptionSnapshot] = [:]
        for (key, entry) in entries where !gone.contains(key.lowercased()) {
            var own = entry
            own.localNotes = entry.localNotes.filter { !archivedNotes.contains($0.id) }
            withheld[key] = own
        }
        return .checked(withheld: withheld)
    }

    /// `contents` with version 2 taken in, when it was not and its
    /// provenance is known: every entry kept apart for its account.
    private static func takingIn(_ versionTwo: VersionTwo, to contents: Contents) -> Contents {
        guard !contents.tookVersionTwo else { return contents }
        var taken = contents
        switch versionTwo.provenance {
        case .unknown:
            return contents
        case .nothing:
            break
        case .checked(let withheld):
            for (key, entry) in withheld { withhold(entry, for: key, in: &taken) }
        }
        taken.tookVersionTwo = true
        return taken
    }

    /// Keeps `entry` apart for `key`, or gives its notes at once to the
    /// account's snapshot here, which the service answered, when it is the
    /// same failed payment.
    private static func withhold(_ entry: SubscriptionSnapshot, for key: String, in contents: inout Contents) {
        if let current = snapshot(contents.accounts[key]) {
            let merged = current.withNotes(keptIn: entry)
            if merged != current, let object = object(merged) {
                contents.accounts[key] = object
                return
            }
        }
        guard let object = object(entry) else { return }
        contents.withheld[key, default: []].append(object)
    }

    /// Writes `contents` beside the file and moves it in, so a failed write
    /// keeps what was there. A file that could not be read is moved aside
    /// first.
    private func write(_ contents: Contents) throws {
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if contents.unreadable { try setAside(file, as: "subscription-accounts-unreadable") }
            var object: [String: Any] = [
                "version": Self.version, "accounts": contents.accounts, "took_version_2": contents.tookVersionTwo,
            ]
            if !contents.withheld.isEmpty { object["withheld"] = contents.withheld }
            if !contents.undecided.isEmpty { object["undecided"] = contents.undecided }
            try Self.write(object, to: file)
        } catch {
            throw SubscriptionStoreError.writeFailed(path: file.path)
        }
    }

    private static func write(_ object: [String: Any], to file: URL) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
            .write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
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

    /// The version 2 file, until it is taken in, is moved aside unchanged,
    /// once: an earlier build run again finds none at its path, and reads
    /// the service. One that cannot be moved stays, and is not read. Once
    /// there is one moved aside, a file at the path is an earlier build's
    /// later one, and is left.
    private func setAsideVersionTwo(unless taken: Bool) {
        let source = folder.appendingPathComponent(Self.versionTwoName)
        let original = folder.appendingPathComponent(Self.versionTwoOriginalName)
        guard !taken, FileManager.default.fileExists(atPath: source.path),
              !FileManager.default.fileExists(atPath: original.path) else { return }
        try? FileManager.default.moveItem(at: source, to: original)
    }

    /// The names of the earlier build's files set aside in the folder;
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

    fileprivate static func snapshot(_ entry: Any?) -> SubscriptionSnapshot? {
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
    public func kept(account: UUID) -> SubscriptionSnapshot? {
        lock.withLock {
            setAsideLegacyFile()
            guard let contents = try? readContents(), !contents.unreadable else { return nil }
            setAsideVersionTwo(unless: contents.tookVersionTwo)
            return Self.snapshot(contents.accounts[Self.key(account)])
        }
    }

    public func undecidedPayment(account: UUID) -> SubscriptionPaymentDue? {
        lock.withLock {
            guard let contents = try? readContents(), !contents.unreadable else { return nil }
            return Self.payment(contents.undecided[Self.key(account)])
        }
    }

    /// Keeps the snapshot for `account`, with the notes already kept for it
    /// on the same failed payment, those kept apart included, leaving every
    /// other account's as it was written; answers what it kept, and what
    /// the account's history says of its failed payment (`news`). A file
    /// that cannot be read is not written over.
    public func keep(_ snapshot: SubscriptionSnapshot, account: UUID) throws -> SubscriptionKept {
        try lock.withLock {
            setAsideLegacyFile()
            let key = Self.key(account)
            let read = try readContents()
            setAsideVersionTwo(unless: read.tookVersionTwo)
            let question = Self.payment(read.undecided[key])
            // Version 2 is read until it is taken in, and after that only
            // to answer this account's undecided payment.
            let versionTwo = read.tookVersionTwo && question == nil ? nil : readVersionTwo()
            var contents = versionTwo.map { Self.takingIn($0, to: read) } ?? read
            let previous = Self.snapshot(contents.accounts[key])
            var keeping = snapshot.withNotes(keptIn: previous)
            var held = snapshot.holdsPayment(of: previous)
            var stillWithheld: [Any] = []
            for object in contents.withheld[key] ?? [] {
                guard let entry = Self.snapshot(object) else {
                    stillWithheld.append(object)
                    continue
                }
                held = held || snapshot.holdsPayment(of: entry)
                // With no notes left to give, it has said all it holds:
                // the payment is kept here from now on.
                if entry.localNotes.isEmpty, case .paymentDue = snapshot.state, snapshot.holdsPayment(of: entry) { continue }
                let merged = keeping.withNotes(keptIn: entry)
                if merged == keeping { stillWithheld.append(object) } else { keeping = merged }
            }
            contents.withheld[key] = stillWithheld.isEmpty ? nil : stillWithheld
            let (news, waiting) = news(
                of: snapshot, heldHere: held, question: question, waited: Self.waiting(read.undecided[key]),
                // With version 2 taken in before this save, this file holds all of it.
                earlier: read.tookVersionTwo && question == nil ? VersionTwo.History.none : versionTwo?.history(of: key) ?? .none)
            contents.undecided[key] = nil
            if news == .unknown, case .paymentDue(let due) = snapshot.state {
                contents.undecided[key] = Self.object(due, waitingFor: waiting)
            }
            guard let object = Self.object(keeping) else { throw SubscriptionStoreError.writeFailed(path: file.path) }
            contents.accounts[key] = object
            try write(contents)
            return SubscriptionKept(snapshot: keeping, news: news)
        }
    }

    /// A source of an account's history before this file, which a question
    /// can wait for while it cannot be read.
    private enum HistorySource: String, CaseIterable {
        case versionTwo = "version_2"
        case setAside = "set_aside"
    }

    private static let waitingKey = "waiting_for"

    /// What the question kept as `entry` waits for; both sources when it
    /// does not say, as a question kept before it did.
    private static func waiting(_ entry: Any?) -> Set<HistorySource> {
        guard let names = (entry as? [String: Any])?[waitingKey] as? [String] else { return Set(HistorySource.allCases) }
        return Set(names.compactMap(HistorySource.init(rawValue:)))
    }

    private static func object(_ payment: SubscriptionPaymentDue, waitingFor sources: Set<HistorySource>) -> Any? {
        guard var entry = object(payment) as? [String: Any] else { return nil }
        entry[waitingKey] = sources.map(\.rawValue).sorted()
        return entry
    }

    /// What the account's history says of the failed payment in `snapshot`,
    /// and, when it cannot say, which sources it waits for. `heldHere` is
    /// whether this file already holds it, `question` the payment this file
    /// keeps as undecided, `waited` what that question waited for, and
    /// `earlier` what version 2 holds of the account.
    ///
    /// A payment this file holds with no question is known. Otherwise the
    /// account's entry in version 2 and the set-aside files answer: one of
    /// them holds the payment (known), or none does (new); while either
    /// cannot be read and neither holds it, the answer is unknown, and the
    /// question is kept with the source it waits for. A question that
    /// waited for version 2, whose file is gone, can no longer be answered
    /// by it, and is closed as known, so that nothing is announced that an
    /// earlier build may have announced. One that waited for the set-aside
    /// files alone is answered by them, as there never was a version 2.
    private func news(
        of snapshot: SubscriptionSnapshot, heldHere: Bool, question: SubscriptionPaymentDue?, waited: Set<HistorySource>,
        earlier: VersionTwo.History
    ) -> (PaymentNews, Set<HistorySource>) {
        guard case .paymentDue(let due) = snapshot.state else { return (.known, []) }
        let asked = question.map(due.isSamePayment) == true
        if heldHere, !asked { return (.known, []) }
        if case .entry(let entry) = earlier, snapshot.holdsPayment(of: entry) { return (.known, []) }
        let setAside = setAsideSnapshots()
        if setAside?.contains(where: snapshot.holdsPayment) == true { return (.known, []) }
        var waiting: Set<HistorySource> = []
        if case .unreadable = earlier { waiting.insert(.versionTwo) }
        if setAside == nil { waiting.insert(.setAside) }
        if !waiting.isEmpty { return (.unknown, waiting) }
        if case .missing = earlier, asked, waited.contains(.versionTwo) { return (.known, []) }
        return (.new, [])
    }

    /// The snapshots of the earlier build's files, set aside or not yet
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
