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
/// (the `legacy_claims` and `legacy_owners` they recorded). This build
/// reads that file and never writes it, so such a build run again keeps
/// its own file and leaves this one. Version 2 is taken in once, by the
/// first save after every set-aside file can be listed, read and decoded;
/// until then its provenance is unknown and nothing of it is shown or
/// written here (`versionTwo`). Taken in, an entry's notes of a set-aside
/// file, by their id, are left out; an entry that is a set-aside snapshot
/// is not shown, and the notes its account wrote on it are kept apart
/// (`withheld`) until the service answers that same failed payment for
/// that account, when they are given back.
public final class SubscriptionStore: SubscriptionStoring, @unchecked Sendable {
    public static let fileName = "subscription-accounts-v3.json"
    /// The file of the builds that kept one snapshot for no account.
    public static let legacyFileName = "subscription.json"
    /// Where that file is moved, unchanged.
    public static let setAsideName = "subscription-v1.json"
    /// The version 2 file of the builds before, read and never written.
    public static let versionTwoName = "subscription-accounts.json"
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

    /// The file as JSON objects: each account's snapshot as written, the
    /// snapshots kept apart for the notes their account wrote on them, and
    /// whether version 2 was taken in. Empty when there is no file;
    /// `unreadable` when there is one that is not of this shape.
    private struct Contents {
        var accounts: [String: Any] = [:]
        var withheld: [String: [Any]] = [:]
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
            tookVersionTwo: object["took_version_2"] as? Bool ?? false)
    }

    /// What the version 2 file holds for this build.
    private enum VersionTwo {
        /// No file, or not one of version 2: nothing to take in.
        case nothing
        /// Its provenance cannot be checked now: the file, the folder's
        /// listing or a set-aside file cannot be read, or a set-aside file
        /// cannot be decoded. Nothing of it is shown or taken in; `entries`
        /// are its snapshots, by account, as far as they can be read.
        case unknown(entries: [String: SubscriptionSnapshot])
        /// What may be shown, and what is kept apart for its account's notes.
        case checked(shown: [String: SubscriptionSnapshot], withheld: [String: SubscriptionSnapshot])
    }

    private func readVersionTwo() -> VersionTwo {
        let data: Data
        do {
            data = try Data(contentsOf: folder.appendingPathComponent(Self.versionTwoName))
        } catch CocoaError.fileReadNoSuchFile {
            return .nothing
        } catch {
            return .unknown(entries: [:])
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["version"] as? Int == 2, let accounts = object["accounts"] as? [String: Any]
        else { return .nothing }
        let entries = accounts.compactMapValues(Self.snapshot)
        var markers: [String: String] = [:]
        for name in ["legacy_claims", "legacy_owners"] {
            markers.merge(object[name] as? [String: String] ?? [:]) { first, _ in first }
        }
        guard let names = try? setAsideFiles() else { return .unknown(entries: entries) }
        var archived: [SubscriptionSnapshot] = []
        for name in names {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let snapshot = try? JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data)
            else { return .unknown(entries: entries) }
            archived.append(snapshot)
        }
        return checked(entries, archived: archived, gone: Set(markers.filter { !names.contains($0.key) }.values))
    }

    /// The entries of a version 2 file checked against every set-aside
    /// file. An entry is left out when a marker names its account for a
    /// set-aside file that is gone: what it took cannot be told from its
    /// own. One that, without its notes, is a set-aside snapshot is not
    /// shown, and its notes that are not a set-aside file's are kept apart.
    /// Of any other entry, the notes of a set-aside file are left out. An
    /// entry this build cannot read is not taken in.
    private func checked(
        _ entries: [String: SubscriptionSnapshot], archived: [SubscriptionSnapshot], gone: Set<String>
    ) -> VersionTwo {
        let archivedNotes = Set(archived.flatMap(\.localNotes).map(\.id))
        let archivedBare = archived.map(Self.withoutNotes)
        let gone = Set(gone.map { $0.lowercased() })
        var shown: [String: SubscriptionSnapshot] = [:]
        var withheld: [String: SubscriptionSnapshot] = [:]
        for (key, entry) in entries where !gone.contains(key.lowercased()) {
            var own = entry
            own.localNotes = entry.localNotes.filter { !archivedNotes.contains($0.id) }
            if archivedBare.contains(Self.withoutNotes(entry)) {
                if !own.localNotes.isEmpty { withheld[key] = own }
            } else {
                shown[key] = own
            }
        }
        return .checked(shown: shown, withheld: withheld)
    }

    /// `contents` with version 2 taken in, when it was not and its
    /// provenance is known. An entry of an account that has a snapshot
    /// here already gives it only its notes, as a withheld one does.
    private static func takingIn(_ versionTwo: VersionTwo, to contents: Contents) -> Contents {
        guard !contents.tookVersionTwo else { return contents }
        var taken = contents
        switch versionTwo {
        case .unknown:
            return contents
        case .nothing:
            break
        case .checked(let shown, let withheld):
            for (key, entry) in shown {
                if taken.accounts[key] == nil, let object = object(entry) {
                    taken.accounts[key] = object
                } else if !entry.localNotes.isEmpty {
                    withhold(entry, for: key, in: &taken)
                }
            }
            for (key, entry) in withheld { withhold(entry, for: key, in: &taken) }
        }
        taken.tookVersionTwo = true
        return taken
    }

    /// Keeps `entry`'s notes apart for `key`, or gives them to the
    /// account's snapshot at once when it is the same failed payment.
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

    private static func withoutNotes(_ snapshot: SubscriptionSnapshot) -> SubscriptionSnapshot {
        var bare = snapshot
        bare.localNotes = []
        return bare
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

    private static func snapshot(_ entry: Any?) -> SubscriptionSnapshot? {
        guard let entry, JSONSerialization.isValidJSONObject(entry),
              let data = try? JSONSerialization.data(withJSONObject: entry) else { return nil }
        return try? JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data)
    }

    private static func object(_ snapshot: SubscriptionSnapshot) -> Any? {
        try? JSONSerialization.jsonObject(with: JSONEncoder.subscription.encode(snapshot))
    }

    /// The snapshot kept for `account`. Nil when there is none, or the file
    /// cannot be read: the subscription is unknown.
    public func kept(account: UUID) -> SubscriptionSnapshot? {
        lock.withLock {
            setAsideLegacyFile()
            guard let contents = try? readContents(), !contents.unreadable else { return nil }
            let versionTwo = contents.tookVersionTwo ? .nothing : readVersionTwo()
            return Self.snapshot(Self.takingIn(versionTwo, to: contents).accounts[Self.key(account)])
        }
    }

    /// Keeps the snapshot for `account`, with the notes already kept for it
    /// on the same failed payment, those kept apart included, leaving every
    /// other account's as it was written; answers what it kept, and whether
    /// the account already held that failed payment, here, kept apart, or
    /// in a version 2 file of unknown provenance, so it is never announced
    /// as new when that cannot be told. A file that cannot be read is not
    /// written over.
    public func keep(_ snapshot: SubscriptionSnapshot, account: UUID) throws -> SubscriptionKept {
        try lock.withLock {
            setAsideLegacyFile()
            let key = Self.key(account)
            let read = try readContents()
            let versionTwo = read.tookVersionTwo ? .nothing : readVersionTwo()
            var contents = Self.takingIn(versionTwo, to: read)
            let kept = SubscriptionKept.keeping(snapshot, over: Self.snapshot(contents.accounts[key]))
            var keeping = kept.snapshot
            var held = kept.heldPayment
            var stillWithheld: [Any] = []
            for object in contents.withheld[key] ?? [] {
                guard let entry = Self.snapshot(object) else {
                    stillWithheld.append(object)
                    continue
                }
                held = held || SubscriptionKept.keeping(snapshot, over: entry).heldPayment
                let merged = keeping.withNotes(keptIn: entry)
                if merged == keeping { stillWithheld.append(object) } else { keeping = merged }
            }
            contents.withheld[key] = stillWithheld.isEmpty ? nil : stillWithheld
            if case .unknown(let entries) = versionTwo, let entry = entries[key] {
                held = held || SubscriptionKept.keeping(snapshot, over: entry).heldPayment
            }
            guard let object = Self.object(keeping) else { throw SubscriptionStoreError.writeFailed(path: file.path) }
            contents.accounts[key] = object
            try write(contents)
            return SubscriptionKept(snapshot: keeping, heldPayment: held)
        }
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
