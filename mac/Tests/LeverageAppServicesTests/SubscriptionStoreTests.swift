import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageAppServices

/// FR-023: the subscription's state is kept on the owner's Mac, in a file of
/// its own in the support folder, outside the event log.
@Suite("SubscriptionStore")
struct SubscriptionStoreTests {
    private static let day = Date(timeIntervalSince1970: 1_800_000_000)
    private static let later = Date(timeIntervalSince1970: 1_801_209_600)

    static let card = SubscriptionPaymentMethod(kind: .card, brand: "visa", last4: "4242", expMonth: 12, expYear: 2030)

    static let states: [SubscriptionSnapshot] = [
        .none,
        SubscriptionSnapshot(.active(plan: .plus, renewsOn: day), paymentMethod: card),
        SubscriptionSnapshot(
            .paymentDue(SubscriptionPaymentDue(plan: .pro, amountCents: 10_000, declinedOn: day, payBy: later)),
            paymentMethod: SubscriptionPaymentMethod(kind: .applePay)),
        SubscriptionSnapshot(.cancelled(plan: .starter, endsOn: later)),
        SubscriptionSnapshot(
            .active(plan: .pro, renewsOn: later), paymentMethod: card,
            nextPayment: SubscriptionNextPayment(amountCents: 10_863, currency: "usd")),
        SubscriptionSnapshot(.paymentDue(SubscriptionPaymentDue(
            plan: .plus, amountCents: 2000, declinedOn: day, payBy: later, periodEndsOn: later))),
    ]

    /// Two made-up hosted accounts.
    static let owner = UUID(uuidString: "5B9144B7-3C5F-4425-90E9-11BF3C65521A")!
    static let other = UUID(uuidString: "0D6E2C1A-7F45-4B8E-9C21-3A5D8E0F1B72")!

    /// A file of the current format holding `snapshot` for `owner`.
    static func file(_ snapshot: String) -> Data {
        Data(#"{"version":3,"accounts":{"\#(owner.uuidString.lowercased())":\#(snapshot)}}"#.utf8)
    }

    @Test("every state written is read back by a new store on the same folder")
    func survivesTheApp() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        for state in Self.states {
            try SubscriptionStore(folder: folder.url).save(state, account: Self.owner)
            #expect(SubscriptionStore(folder: folder.url).load(account: Self.owner) == state)
        }
    }

    @Test("each account reads only its own snapshot, and saving one keeps the other's")
    func perAccount() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let store = SubscriptionStore(folder: folder.url)
        try store.save(Self.states[2], account: Self.owner)
        #expect(store.load(account: Self.other) == .none)
        try store.save(Self.states[1], account: Self.other)
        #expect(SubscriptionStore(folder: folder.url).load(account: Self.owner) == Self.states[2])
        #expect(SubscriptionStore(folder: folder.url).load(account: Self.other) == Self.states[1])
    }

    @Test("a missing file, a missing folder, an empty file and a file of anything else read as no subscription")
    func unreadableReadsAsNone() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.load(account: Self.owner) == .none)
        #expect(store.kept(account: Self.owner) == nil, "nothing heard from the service yet is unknown")
        #expect(SubscriptionStore(folder: folder.path("not", "there")).load(account: Self.owner) == .none)
        try store.save(SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.day)), account: Self.owner)
        let file = folder.path(SubscriptionStore.fileName)
        try Data().write(to: file)
        #expect(store.load(account: Self.owner) == .none)
        try Self.file(#"{"status":"gold"}"#).write(to: file)
        #expect(store.load(account: Self.owner) == .none)
        try Self.file(#"{"status":"active","renews_on":"2027-01-15T00:00:00Z"}"#).write(to: file)
        #expect(store.load(account: Self.owner) == .none)
        // A plan the app has never heard of is still a plan: the service lists them.
        try Self.file(#"{"status":"active","plan":"platinum","renews_on":"2027-01-15T00:00:00Z"}"#).write(to: file)
        #expect(store.load(account: Self.owner).state.plan == SubscriptionPlan(key: "platinum"))
    }

    @Test("the file is made in a folder that was not there, only the owner can read it, and it holds no event")
    func privateFile() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let nested = folder.path("support")
        try SubscriptionStore(folder: nested).save(Self.states[2], account: Self.owner)
        let path = nested.appendingPathComponent(SubscriptionStore.fileName).path
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        let text = String(decoding: try #require(FileManager.default.contents(atPath: path)), as: UTF8.self)
        #expect(text.contains(#""status":"payment_due""#))
        #expect(text.contains(#""plan":"pro""#))
        #expect(text.contains(#""version":3"#))
    }

    @Test("a state that cannot be written throws and keeps the one that was there")
    func failedWriteKeepsTheOldState() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let store = SubscriptionStore(folder: folder.url)
        try store.save(Self.states[1], account: Self.owner)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.url.path) }
        #expect(throws: SubscriptionStoreError.self) { try store.save(.none, account: Self.owner) }
        #expect(store.load(account: Self.owner) == Self.states[1])
    }

    @Test("of the payment method the file keeps the summary of FR-016 and nothing more")
    func paymentSummaryOnly() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try SubscriptionStore(folder: folder.url).save(Self.states[1], account: Self.owner)
        let path = folder.path(SubscriptionStore.fileName).path
        let data = try #require(FileManager.default.contents(atPath: path))
        let file = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let accounts = try #require(file["accounts"] as? [String: Any])
        let object = try #require(accounts[Self.owner.uuidString.lowercased()] as? [String: Any])
        let method = try #require(object["payment_method"] as? [String: Any])
        #expect(Set(method.keys) == ["kind", "brand", "last4", "exp_month", "exp_year"])
        #expect(method["last4"] as? String == "4242")
    }

    // MARK: the released build's file

    /// A failed payment the released build kept, with the owner's note.
    static let due = SubscriptionPaymentDue(plan: .plus, amountCents: 2000, declinedOn: day, payBy: later)
    static let otherDue = SubscriptionPaymentDue(plan: .plus, amountCents: 2000, declinedOn: later, payBy: later)

    /// `subscription.json` as the released build wrote it: a bare snapshot,
    /// `JSONEncoder.subscription`'s output, with the owner's note (FR-140).
    static let releasedFile = Data((#"{"local_notes":[{"created_at":"2027-01-15T08:00:00Z","#
        + #""id":"7c0e6b0a-2b4d-4f55-9e7a-2d3c4b5a6f70","inbox_item_id":"5b5c61b0-0000-4000-8000-000000000018","#
        + #""text":"made-up note"}],"payment_due":{"amount_cents":2000,"declined_on":"2027-01-15T08:00:00Z","#
        + #""pay_by":"2027-01-29T08:00:00Z","plan":"plus"},"status":"payment_due"}"#).utf8)
    /// A later file of the released build, after a rollback: an active plan.
    static let releasedActive = Data(#"{"plan":"plus","renews_on":"2027-02-15T00:00:00Z","status":"active"}"#.utf8)

    /// What the released build reads from the folder: `.none` when its file
    /// is missing or is not a snapshot.
    static func releasedRead(_ folder: TemporaryFolder) -> SubscriptionSnapshot {
        FileManager.default.contents(atPath: folder.path(SubscriptionStore.legacyFileName).path)
            .flatMap { try? JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: $0) } ?? .none
    }

    @Test("the released file here is the released writer's own output, a failed payment with a note")
    func releasedFormat() throws {
        let snapshot = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: Self.releasedFile)
        #expect(snapshot.state == .paymentDue(Self.due))
        #expect(snapshot.localNotes.map(\.text) == ["made-up note"])
        let written = String(decoding: try JSONEncoder.subscription.encode(snapshot), as: UTF8.self)
        #expect(written == String(decoding: Self.releasedFile, as: UTF8.self))
    }

    @Test("upgrading sets the released file aside unchanged and shows nothing of it to any account")
    func upgrade() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.legacyFileName))
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.kept(account: Self.owner) == nil, "it holds no account id: unknown to every account")
        #expect(store.kept(account: Self.other) == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path(SubscriptionStore.legacyFileName).path))
        let aside = folder.path(SubscriptionStore.setAsideName)
        #expect(try Data(contentsOf: aside) == Self.releasedFile, "kept, with its notes, never deleted")
        // The service answers the very payment it kept: none of its notes are given.
        #expect(try store.save(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner).localNotes.isEmpty)
        #expect(store.load(account: Self.owner).localNotes.isEmpty)
        #expect(try Data(contentsOf: aside) == Self.releasedFile)
    }

    @Test("rolled back, the released build finds no file; upgrading again sets its new file aside too, unchanged")
    func rollback() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.legacyFileName))
        let store = SubscriptionStore(folder: folder.url)
        try store.save(Self.states[1], account: Self.owner)
        #expect(Self.releasedRead(folder) == .none)
        // The released build reads the service and writes its own file again.
        try Self.releasedActive.write(to: folder.path(SubscriptionStore.legacyFileName))
        let again = SubscriptionStore(folder: folder.url)
        #expect(again.load(account: Self.owner) == Self.states[1])
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.setAsideName)) == Self.releasedFile)
        let second = folder.path(SubscriptionStore.setAsideName.replacingOccurrences(of: ".json", with: "-2.json"))
        #expect(try Data(contentsOf: second) == Self.releasedActive)
        #expect(again.kept(account: Self.other) == nil)
    }

    @Test("a new store sets the released file aside at once, before any read or save, so a rollback never reads it")
    func setAsideAtStartup() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.legacyFileName))
        _ = SubscriptionStore(folder: folder.url)
        #expect(!FileManager.default.fileExists(atPath: folder.path(SubscriptionStore.legacyFileName).path))
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.setAsideName)) == Self.releasedFile)
        #expect(Self.releasedRead(folder) == .none)
    }

    // MARK: files of the builds that gave the released file's notes to an account

    static let importedNote = InboxNote(
        id: UUID(uuidString: "7C0E6B0A-2B4D-4F55-9E7A-2D3C4B5A6F70")!, inboxItemID: UUID(uuidString: "5B5C61B0-0000-4000-8000-000000000018")!,
        text: "made-up note", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    static let authoredNote = InboxNote(
        id: UUID(uuidString: "11111111-2222-4333-8444-555555555555")!, inboxItemID: UUID(uuidString: "5B5C61B0-0000-4000-8000-000000000018")!,
        text: "made-up note of this account", createdAt: Date(timeIntervalSince1970: 1_800_100_000))

    /// The file of the builds of #275, #292 and #296, which wrote version 2.
    static let versionTwoFile = "subscription-accounts.json"

    /// A version 2 file, as #275, #292 and #296 wrote it, holding `snapshot` for `owner`.
    static func versionTwo(_ snapshot: SubscriptionSnapshot, markers: String = "") throws -> Data {
        let entry = String(decoding: try JSONEncoder.subscription.encode(snapshot), as: UTF8.self)
        return Data(#"{\#(markers)"accounts":{"\#(owner.uuidString.lowercased())":\#(entry)},"version":2}"#.utf8)
    }

    /// The failed payment the service reports for the owner, which is not
    /// the released file's: another amount.
    static let ownersDue = SubscriptionPaymentDue(plan: .pro, amountCents: 10_000, declinedOn: day, payBy: later)

    @Test("nothing of a version 2 file is shown; the service's answer for the same payment gets the account's own notes, never those of the released file")
    func importedNotesHidden() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.setAsideName))
        var entry = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        entry.localNotes = [Self.importedNote, Self.authoredNote]
        let original = try Self.versionTwo(entry)
        try original.write(to: folder.path(Self.versionTwoFile))
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.kept(account: Self.owner) == nil, "unknown until the service answers")
        #expect(!FileManager.default.fileExists(atPath: folder.path(SubscriptionStore.fileName).path), "a read writes nothing")

        // The next save writes version 3 in its own file. The version 2
        // file's own bytes are kept, moved aside.
        try store.save(Self.states[1], account: Self.other)
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.versionTwoOriginalName)) == original)
        let text = String(decoding: try Data(contentsOf: folder.path(SubscriptionStore.fileName)), as: UTF8.self)
        #expect(text.contains(#""version":3"#))
        #expect(!text.contains(Self.importedNote.id.uuidString.lowercased()))
        let again = SubscriptionStore(folder: folder.url)
        #expect(again.kept(account: Self.owner) == nil)
        #expect(again.kept(account: Self.other) == Self.states[1])
        let kept = try again.keep(SubscriptionSnapshot(.paymentDue(Self.ownersDue)), account: Self.owner)
        #expect(kept.snapshot.localNotes == [Self.authoredNote] && kept.news == .known)
    }

    @Test("a version 2 entry that is the released file's snapshot, with a note added, is not shown")
    func importedSnapshotHidden() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.setAsideName))
        var entry = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: Self.releasedFile)
        entry.localNotes.append(Self.authoredNote)
        try Self.versionTwo(entry, markers: #""legacy_owners":{"subscription-v1.json":"\#(Self.owner.uuidString.lowercased())"},"#)
            .write(to: folder.path(Self.versionTwoFile))
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.kept(account: Self.owner) == nil, "unknown until the service answers")
        try store.save(Self.states[1], account: Self.other)
        let text = String(decoding: try Data(contentsOf: folder.path(SubscriptionStore.fileName)), as: UTF8.self)
        #expect(!text.contains("legacy_owners"))
        #expect(SubscriptionStore(folder: folder.url).kept(account: Self.owner) == nil)
    }

    @Test("a version 2 entry of an account a marker names for a set-aside file that is gone is not shown")
    func markerWithoutArchiveHidden() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        var entry = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        entry.localNotes = [Self.authoredNote]
        try Self.versionTwo(entry, markers: #""legacy_claims":{"subscription-v1.json":"\#(Self.owner.uuidString.lowercased())"},"#)
            .write(to: folder.path(Self.versionTwoFile))
        #expect(SubscriptionStore(folder: folder.url).kept(account: Self.owner) == nil)
    }

    @Test("a set-aside file that cannot be read hides every version 2 entry")
    func unreadableArchiveHidesAll() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let archive = folder.path(SubscriptionStore.setAsideName)
        try Self.releasedFile.write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: archive.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path) }
        try Self.versionTwo(Self.states[1]).write(to: folder.path(Self.versionTwoFile))
        #expect(SubscriptionStore(folder: folder.url).kept(account: Self.owner) == nil)
    }

    // Finding 4 of the third review of #301: a version 2 file with no
    // set-aside file and no marker. An earlier build may have given this
    // entry and its note to the account from a file that is gone, and
    // nothing here says it did not.
    @Test("a version 2 entry with no set-aside file and no marker to say whose it was is not shown; its notes wait for the service to answer that payment for the account")
    func versionTwoWithoutArchiveShowsNothing() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        var entry = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        entry.localNotes = [Self.authoredNote]
        let original = try Self.versionTwo(entry)
        try original.write(to: folder.path(Self.versionTwoFile))
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.kept(account: Self.owner) == nil)
        try store.save(Self.states[1], account: Self.other)
        #expect(SubscriptionStore(folder: folder.url).kept(account: Self.owner) == nil, "taken in, and still not shown")
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.versionTwoOriginalName)) == original, "kept for recovery")

        // The service answers another payment for the account: the note stays apart.
        let other = try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner)
        #expect(other.snapshot.localNotes.isEmpty && other.news == .new)
        #expect(store.kept(account: Self.owner)?.localNotes.isEmpty == true)
        // It answers the payment the note is on: the note is the account's.
        let same = try store.keep(SubscriptionSnapshot(.paymentDue(Self.ownersDue)), account: Self.owner)
        #expect(same.snapshot.localNotes == [Self.authoredNote])
        #expect(same.news == .known, "the earlier build held it")
    }

    // Finding 7 of the third review of #301: half a version 2 file.
    @Test("a version 2 file that is not whole is unknown, not empty: nothing is taken in or announced until it is repaired")
    func truncatedVersionTwoIsUnknown() throws {
        var entry = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        entry.localNotes = [Self.authoredNote]
        let whole = try Self.versionTwo(entry)
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try whole.prefix(whole.count / 2).write(to: folder.path(Self.versionTwoFile))
        let due = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        let store = SubscriptionStore(folder: folder.url)
        #expect(try store.keep(due, account: Self.owner).news == .unknown, "the earlier build may have announced it")
        let text = String(decoding: try Data(contentsOf: folder.path(SubscriptionStore.fileName)), as: UTF8.self)
        #expect(text.contains(#""took_version_2":false"#), "the migration waits")

        // Repaired: taken in now, with its note, and never announced.
        try whole.write(to: folder.path(SubscriptionStore.versionTwoOriginalName))
        let kept = try SubscriptionStore(folder: folder.url).keep(due, account: Self.owner)
        #expect(kept.news == .known && kept.snapshot.localNotes == [Self.authoredNote])
    }

    // Finding 1 on #301: an archive that is there but cannot be decoded.
    @Test("a set-aside file that cannot be decoded is unknown provenance: every version 2 entry is withheld, and nothing is promoted until it can be checked")
    func undecodableArchiveDefers() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let archive = folder.path(SubscriptionStore.setAsideName)
        try Self.releasedFile.prefix(40).write(to: archive)
        var entry = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        entry.localNotes = [Self.importedNote, Self.authoredNote]
        try Self.versionTwo(entry, markers: #""legacy_owners":{"subscription-v1.json":"\#(Self.owner.uuidString.lowercased())"},"#)
            .write(to: folder.path(Self.versionTwoFile))
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.kept(account: Self.owner) == nil)
        try store.save(Self.states[1], account: Self.other)
        let text = String(decoding: try Data(contentsOf: folder.path(SubscriptionStore.fileName)), as: UTF8.self)
        #expect(!text.contains(Self.importedNote.id.uuidString.lowercased()), "nothing of it promoted")
        #expect(!text.contains(Self.authoredNote.id.uuidString.lowercased()))
        #expect(SubscriptionStore(folder: folder.url).kept(account: Self.owner) == nil)

        // The archive can be checked again: the migration it deferred runs,
        // and the service's answer gets the account's own note alone.
        try Self.releasedFile.write(to: archive)
        let later = SubscriptionStore(folder: folder.url)
        try later.save(Self.states[1], account: Self.other)
        #expect(later.kept(account: Self.owner) == nil)
        let kept = try later.keep(SubscriptionSnapshot(.paymentDue(Self.ownersDue)), account: Self.owner)
        #expect(kept.snapshot.localNotes == [Self.authoredNote])
    }

    @Test("a folder whose set-aside files cannot be listed is unknown provenance: every version 2 entry is withheld")
    func unlistableFolderDefers() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.setAsideName))
        var entry = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        entry.localNotes = [Self.importedNote]
        try Self.versionTwo(entry).write(to: folder.path(Self.versionTwoFile))
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: folder.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.url.path) }
        #expect(SubscriptionStore(folder: folder.url).kept(account: Self.owner) == nil)
    }

    // Finding 8 on #301.
    @Test("a version 2 entry that is the released file's snapshot keeps the note its account wrote, and gives it back when the service confirms that payment")
    func authoredNoteOfImportedSnapshotKept() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.setAsideName))
        var entry = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: Self.releasedFile)
        entry.localNotes.append(Self.authoredNote)
        try Self.versionTwo(entry, markers: #""legacy_owners":{"subscription-v1.json":"\#(Self.owner.uuidString.lowercased())"},"#)
            .write(to: folder.path(Self.versionTwoFile))
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.kept(account: Self.owner) == nil, "withheld until the service answers")
        try store.save(Self.states[1], account: Self.other)
        #expect(SubscriptionStore(folder: folder.url).kept(account: Self.owner) == nil)

        // Another payment first: the note stays withheld, not dropped.
        let again = SubscriptionStore(folder: folder.url)
        #expect(try again.save(SubscriptionSnapshot(.paymentDue(Self.otherDue)), account: Self.owner).localNotes.isEmpty)
        // The service confirms the payment the note was written on.
        let kept = try again.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner)
        #expect(kept.snapshot.localNotes == [Self.authoredNote], "the account's own note, and only it")
        #expect(kept.news == .known, "never announced as new")
        #expect(SubscriptionStore(folder: folder.url).kept(account: Self.owner)?.localNotes == [Self.authoredNote])
    }

    // MARK: the version 2 path, for an earlier build run again

    /// What a build of #296 shows `account`: its entry in
    /// `subscription-accounts.json`, as written. The builds of #275 and
    /// #292 also read a set-aside file for the account a marker there names.
    static func versionTwoBuildRead(_ account: UUID, in folder: TemporaryFolder) -> (entry: String?, markers: Bool) {
        guard let data = FileManager.default.contents(atPath: folder.path(versionTwoFile).path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["version"] as? Int == 2, let accounts = object["accounts"] as? [String: Any] else { return (nil, false) }
        let entry = accounts[account.uuidString.lowercased()].flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        return (entry.map { String(decoding: $0, as: UTF8.self) },
                object["legacy_claims"] != nil || object["legacy_owners"] != nil)
    }

    // Finding 4 of the second review of #301: the version 2 file stayed at
    // its path with the note taken from the released file, where an earlier
    // build run again shows it. Now the file is moved aside at once and the
    // path stays empty: nothing in the file says which entry is its
    // account's own (finding 4 of the third review).
    @Test("the version 2 path is left empty: an earlier build run again reads nothing of what this build withholds")
    func versionTwoPathIsLeftEmpty() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.setAsideName))
        var entry = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        entry.localNotes = [Self.importedNote, Self.authoredNote]
        let original = try Self.versionTwo(
            entry, markers: #""legacy_claims":{"subscription-v1.json":"\#(Self.owner.uuidString.lowercased())"},"#)
        try original.write(to: folder.path(Self.versionTwoFile))

        // At once, before any read or save, as the released file is.
        _ = SubscriptionStore(folder: folder.url)
        #expect(Self.versionTwoBuildRead(Self.owner, in: folder) == (nil, false))
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.versionTwoOriginalName)) == original)

        // Taken in by the first save, of any account, and after the
        // service's answer for the owner: still nothing at the path.
        let store = SubscriptionStore(folder: folder.url)
        try store.save(Self.states[1], account: Self.other)
        _ = try store.keep(SubscriptionSnapshot(.paymentDue(Self.ownersDue)), account: Self.owner)
        #expect(!FileManager.default.fileExists(atPath: folder.path(Self.versionTwoFile).path))
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.versionTwoOriginalName)) == original)
    }

    @Test("a version 2 file that cannot be moved aside is not read: nothing of it is shown or taken in until it can be")
    func versionTwoNotMovedIsNotRead() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        var entry = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        entry.localNotes = [Self.authoredNote]
        try Self.versionTwo(entry).write(to: folder.path(Self.versionTwoFile))
        // The name it is moved to is taken by a folder.
        try FileManager.default.createDirectory(at: folder.path(SubscriptionStore.versionTwoOriginalName), withIntermediateDirectories: false)
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.kept(account: Self.owner) == nil)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.ownersDue)), account: Self.owner).news == .unknown)
        try FileManager.default.removeItem(at: folder.path(SubscriptionStore.versionTwoOriginalName))
        let kept = try SubscriptionStore(folder: folder.url).keep(SubscriptionSnapshot(.paymentDue(Self.ownersDue)), account: Self.owner)
        #expect(kept.news == .known && kept.snapshot.localNotes == [Self.authoredNote])
    }

    // MARK: one failed payment, by everything the service says of it

    // Finding 6 of the second review of #301: the released file's payment
    // (Plus, $20) and the owner's (Pro, $100) were declined at the same
    // moment. A note withheld on the first is not given to the second.
    @Test("a withheld note is given back only to that very payment, not to another declined at the same moment")
    func sameMomentIsNotTheSamePayment() throws {
        #expect(Self.due.declinedOn == Self.ownersDue.declinedOn && !Self.due.isSamePayment(as: Self.ownersDue))
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.setAsideName))
        var entry = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: Self.releasedFile)
        entry.localNotes.append(Self.authoredNote)
        try Self.versionTwo(entry).write(to: folder.path(Self.versionTwoFile))
        let store = SubscriptionStore(folder: folder.url)

        let another = try store.keep(SubscriptionSnapshot(.paymentDue(Self.ownersDue)), account: Self.owner)
        #expect(another.snapshot.localNotes.isEmpty, "the note stays withheld")
        #expect(another.news == .new, "and that payment is announced")
        let confirmed = try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner)
        #expect(confirmed.snapshot.localNotes == [Self.authoredNote])
        #expect(confirmed.news == .known)
    }

    @Test("notes kept on a failed payment are not given to another declined at the same moment, and it is new")
    func notesStayWithTheirPayment() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let store = SubscriptionStore(folder: folder.url)
        var noted = SubscriptionSnapshot(.paymentDue(Self.due))
        noted.localNotes = [Self.authoredNote]
        try store.save(noted, account: Self.owner)
        let another = try store.keep(SubscriptionSnapshot(.paymentDue(Self.ownersDue)), account: Self.owner)
        #expect(another.snapshot.localNotes.isEmpty && another.news == .new)
    }

    // MARK: a history that cannot be read

    /// A folder whose version 2 file, moved aside, holds `entry` for `owner`.
    private static func withVersionTwo(_ entry: SubscriptionSnapshot) throws -> (TemporaryFolder, URL) {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try versionTwo(entry).write(to: folder.path(versionTwoFile))
        _ = SubscriptionStore(folder: folder.url)
        return (folder, folder.path(SubscriptionStore.versionTwoOriginalName))
    }

    // Finding 8 of the second review of #301: version 2 cannot be read and
    // version 3 can be written. The earlier build announced this payment,
    // or did not: nothing says which, so the answer is neither.
    @Test("a failed payment kept while version 2 cannot be read is undecided, across restarts, until the first save that can read it",
          arguments: [true, false])
    func unreadableHistoryIsUndecided(announcedBefore: Bool) throws {
        let before = SubscriptionSnapshot(announcedBefore ? .paymentDue(Self.ownersDue) : .active(plan: .pro, renewsOn: Self.later))
        let (folder, original) = try Self.withVersionTwo(before)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: original.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: original.path) }
        let due = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        let store = SubscriptionStore(folder: folder.url)
        #expect(try store.keep(due, account: Self.owner).news == .unknown)
        #expect(store.undecidedPayment(account: Self.owner) == Self.ownersDue)
        #expect(store.undecidedPayment(account: Self.other) == nil)
        // Kept here now, and still not known: the question is kept with it.
        let restarted = SubscriptionStore(folder: folder.url)
        #expect(restarted.kept(account: Self.owner) == due)
        #expect(restarted.undecidedPayment(account: Self.owner) == Self.ownersDue)
        #expect(try restarted.keep(due, account: Self.owner).news == .unknown)

        // Readable again. The save that decides it is a note's.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: original.path)
        var noted = due
        noted.localNotes = [Self.authoredNote]
        let decided = SubscriptionStore(folder: folder.url)
        #expect(try decided.keep(noted, account: Self.owner).news == (announcedBefore ? .known : .new))
        #expect(decided.undecidedPayment(account: Self.owner) == nil)
        #expect(try decided.keep(noted, account: Self.owner).news == .known, "decided once")
        #expect(SubscriptionStore(folder: folder.url).undecidedPayment(account: Self.owner) == nil)
    }

    @Test("an undecided payment is still decided from version 2 after another account's save took version 2 in")
    func undecidedOutlivesTheTakingIn() throws {
        let (folder, original) = try Self.withVersionTwo(SubscriptionSnapshot(.paymentDue(Self.ownersDue)))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: original.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: original.path) }
        let due = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        let store = SubscriptionStore(folder: folder.url)
        #expect(try store.keep(due, account: Self.owner).news == .unknown)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: original.path)
        try store.save(Self.states[1], account: Self.other)
        #expect(store.undecidedPayment(account: Self.owner) == Self.ownersDue, "another account's save decides nothing of it")
        #expect(try store.keep(due, account: Self.owner).news == .known, "the earlier build held it")
        #expect(store.undecidedPayment(account: Self.owner) == nil)
    }

    @Test("an undecided payment whose version 2 file is gone is never announced, and one that is paid meanwhile is forgotten")
    func undecidedWithoutHistoryIsClosed() throws {
        let (folder, original) = try Self.withVersionTwo(SubscriptionSnapshot(.paymentDue(Self.ownersDue)))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: original.path)
        let due = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        let store = SubscriptionStore(folder: folder.url)
        #expect(try store.keep(due, account: Self.owner).news == .unknown)
        try FileManager.default.removeItem(at: original)
        #expect(try store.keep(due, account: Self.owner).news == .known)
        #expect(store.undecidedPayment(account: Self.owner) == nil)

        let (paid, unreadable) = try Self.withVersionTwo(SubscriptionSnapshot(.paymentDue(Self.ownersDue)))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path) }
        let other = SubscriptionStore(folder: paid.url)
        #expect(try other.keep(due, account: Self.owner).news == .unknown)
        #expect(try other.keep(Self.states[1], account: Self.owner).news == .known)
        #expect(other.undecidedPayment(account: Self.owner) == nil)
    }

    @Test("a version 2 file whose set-aside files cannot be checked still says what the account held; a payment it does not hold waits for the set-aside files")
    func uncheckedVersionTwoStillAnswers() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.prefix(40).write(to: folder.path(SubscriptionStore.setAsideName))
        try Self.versionTwo(SubscriptionSnapshot(.paymentDue(Self.ownersDue))).write(to: folder.path(Self.versionTwoFile))
        let store = SubscriptionStore(folder: folder.url)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.ownersDue)), account: Self.owner).news == .known)
        #expect(store.undecidedPayment(account: Self.owner) == nil)
        // The set-aside file may hold this one: unknown until it is read.
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner).news == .unknown)
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.setAsideName))
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner).news == .known)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.otherDue)), account: Self.other).news == .new)
    }

    // Finding 8 of the third review of #301: an upgrade straight from the
    // released build, which never had a version 2 file. The question waits
    // for the set-aside file alone, and that file answers it.
    @Test("an undecided payment that waited for a set-aside file alone is answered by that file, with no version 2 file there ever was",
          arguments: [true, false])
    func setAsideFileAnswersItsOwnQuestion(heldThere: Bool) throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let archive = folder.path(SubscriptionStore.setAsideName)
        try Self.releasedFile.write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: archive.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path) }
        // The released file holds `due`; `ownersDue` is another payment.
        let asked = SubscriptionSnapshot(.paymentDue(heldThere ? Self.due : Self.ownersDue))
        let store = SubscriptionStore(folder: folder.url)
        #expect(try store.keep(asked, account: Self.owner).news == .unknown)
        #expect(try SubscriptionStore(folder: folder.url).keep(asked, account: Self.owner).news == .unknown)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        let decided = SubscriptionStore(folder: folder.url)
        #expect(try decided.keep(asked, account: Self.owner).news == (heldThere ? .known : .new))
        #expect(decided.undecidedPayment(account: Self.owner) == nil)
        #expect(try decided.keep(asked, account: Self.owner).news == .known, "decided once")
    }

    // The published builds kept the failed payment they announced in
    // `subscription.json`, for no account. Nothing of it is shown, but the
    // same payment is not announced a second time after the upgrade.
    @Test("a failed payment the released build kept is not announced again after the upgrade, though nothing of its file is shown; another payment is")
    func releasedBuildsPaymentIsNotNew() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.legacyFileName))
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.kept(account: Self.owner) == nil)
        let kept = try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner)
        #expect(kept.news == .known)
        #expect(kept.snapshot.localNotes.isEmpty, "its note is still shown to no account")
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.ownersDue)), account: Self.owner).news == .new,
                "declined at the same moment, and another payment")
    }

    @Test("while a set-aside file cannot be read, a failed payment is undecided; read again, it is known or new")
    func unreadableSetAsideFileIsUndecided() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let archive = folder.path(SubscriptionStore.setAsideName)
        try Self.releasedFile.write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: archive.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path) }
        let store = SubscriptionStore(folder: folder.url)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner).news == .unknown)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.ownersDue)), account: Self.other).news == .unknown)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner).news == .known)
        #expect(store.undecidedPayment(account: Self.owner) == nil)
    }

    // Finding 9 on #301.
    @Test("version 3 has a file of its own: an earlier build's save in between leaves it, and upgrading again reads its notes")
    func versionThreeSurvivesRollback() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        var noted = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        noted.localNotes = [Self.authoredNote]
        let store = SubscriptionStore(folder: folder.url)
        try store.save(noted, account: Self.owner)
        try store.save(Self.states[1], account: Self.other)
        // A build of #296 runs and saves the other account's subscription.
        try Self.versionTwoBuildSave(Self.states[3], account: Self.other, in: folder)
        let upgraded = SubscriptionStore(folder: folder.url)
        #expect(upgraded.kept(account: Self.owner) == noted, "the version 3 notes are read again")
        #expect(upgraded.kept(account: Self.other) == Self.states[1])
        // Version 2 was taken in before: that build's later file is left
        // at its path, and is not taken in (a known limit, docs/DEPLOY.md).
        #expect(Self.versionTwoBuildRead(Self.other, in: folder).entry != nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path(SubscriptionStore.versionTwoOriginalName).path))
        #expect(!(try FileManager.default.contentsOfDirectory(atPath: folder.url.path)
            .contains { $0.hasPrefix("subscription-accounts-unreadable") }))
    }

    /// A save as the builds of #275, #292 and #296 did it: their file is
    /// `subscription-accounts.json`; one not of version 2 is moved aside to
    /// `subscription-accounts-unreadable.json`, and version 2 is written.
    static func versionTwoBuildSave(_ snapshot: SubscriptionSnapshot, account: UUID, in folder: TemporaryFolder) throws {
        let file = folder.path("subscription-accounts.json")
        var accounts: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: file.path) {
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if object?["version"] as? Int == 2, let kept = object?["accounts"] as? [String: Any] {
                accounts = kept
            } else {
                try FileManager.default.moveItem(at: file, to: folder.path("subscription-accounts-unreadable.json"))
            }
        }
        accounts[account.uuidString.lowercased()] = try JSONSerialization.jsonObject(
            with: JSONEncoder.subscription.encode(snapshot))
        try JSONSerialization.data(withJSONObject: ["version": 2, "accounts": accounts]).write(to: file)
    }

    @Test("saving reports whether the account already held that failed payment")
    func keepReportsHeldPayment() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let store = SubscriptionStore(folder: folder.url)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner).news == .new)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner).news == .known)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.other).news == .new)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.otherDue)), account: Self.owner).news == .new)
    }

    @Test("saving a failed payment keeps the notes already kept on it for that account, read under the same lock")
    func saveKeepsNotesOnTheSamePayment() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let store = SubscriptionStore(folder: folder.url)
        let note = InboxNote(id: UUID(), inboxItemID: UUID(), text: "made-up note", createdAt: Self.day)
        var noted = SubscriptionSnapshot(.paymentDue(Self.due))
        noted.localNotes = [note]
        try store.save(noted, account: Self.owner)
        try store.save(SubscriptionSnapshot(.paymentDue(Self.otherDue)), account: Self.other)
        // A caller that could not read them saves the same payment without them.
        let kept = try store.save(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner)
        #expect(kept.localNotes == [note])
        #expect(SubscriptionStore(folder: folder.url).load(account: Self.owner).localNotes == [note])
        // Another account's save, another payment, or a paid one, takes none of them.
        #expect(try store.save(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.other).localNotes.isEmpty)
        #expect(try store.save(SubscriptionSnapshot(.paymentDue(Self.otherDue)), account: Self.owner).localNotes.isEmpty)
        #expect(try store.save(Self.states[1], account: Self.owner).localNotes.isEmpty)
    }

    @Test("a file that cannot be read for any reason but its absence is left as it was, and nothing is saved over it")
    func unreadableFileLeftUntouched() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let store = SubscriptionStore(folder: folder.url)
        try store.save(Self.states[2], account: Self.owner)
        let file = folder.path(SubscriptionStore.fileName)
        let before = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        #expect(throws: SubscriptionStoreError.self) { try store.save(Self.states[1], account: Self.other) }
        #expect(store.kept(account: Self.owner) == nil, "unknown, not No subscription")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try Data(contentsOf: file) == before)
        #expect(SubscriptionStore(folder: folder.url).load(account: Self.owner) == Self.states[2])
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.url.path)
        #expect(names == [SubscriptionStore.fileName], "nothing was set aside or written beside it")
    }

    @Test("saving keeps, as written, another account's snapshot this build cannot read")
    func unreadableEntryKept() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let file = folder.path(SubscriptionStore.fileName)
        let other = Self.other.uuidString.lowercased()
        try Data(#"{"version":3,"accounts":{"\#(other)":{"status":"gold","future":[1,2]}}}"#.utf8).write(to: file)
        try SubscriptionStore(folder: folder.url).save(Self.states[1], account: Self.owner)
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let accounts = try #require(object["accounts"] as? [String: Any])
        let kept = try #require(accounts[other] as? [String: Any])
        #expect(kept["status"] as? String == "gold")
        #expect(kept["future"] as? [Int] == [1, 2])
        #expect(SubscriptionStore(folder: folder.url).load(account: Self.owner) == Self.states[1])
    }

    @Test("a file of accounts that cannot be read is set aside, not written over")
    func unreadableFileSetAside() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let file = folder.path(SubscriptionStore.fileName)
        try Data("not json".utf8).write(to: file)
        try SubscriptionStore(folder: folder.url).save(Self.states[1], account: Self.owner)
        #expect(SubscriptionStore(folder: folder.url).load(account: Self.owner) == Self.states[1])
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.url.path)
        let aside = try #require(names.first { $0.hasPrefix("subscription-accounts-unreadable") })
        #expect(try Data(contentsOf: folder.path(aside)) == Data("not json".utf8))
    }

    // MARK: the plan list

    static let planList = SubscriptionPlanList(
        plans: [
            SubscriptionPlanDetails(
                key: "pro", name: "Pro", amountCents: 10_000, includes: ["Everything in Leverage"],
                support: "Private email support",
                features: PlanFeatureSettings([
                    .agents: PlanFeatureSetting(enabled: true, limit: nil),
                    .analytics: PlanFeatureSetting(enabled: false),
                ]),
                featureLines: ["Unlimited agents"]),
            SubscriptionPlanDetails(
                key: "old", name: "Old", amountCents: 750, currency: "jpy", minorUnitsPerMajor: 1, offered: false),
        ],
        features: [
            PlanFeatureInfo(key: "agents", name: "Agents", counted: true),
            PlanFeatureInfo(key: "analytics", name: "Analytics", counted: false),
        ],
        noSubscription: NoSubscriptionFeatures(
            features: PlanFeatureSettings([.agents: PlanFeatureSetting(enabled: true, limit: 3)]),
            featureLines: ["Up to 3 agents"]))

    @Test("a plan list kept before plan features still reads, with no features and no No subscription")
    func plansKeptBeforeFeatures() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription-plans")
        let old = #"{"plans":[{"amount_cents":2000,"currency":"usd","includes":["Everything in Leverage"],"#
            + #""interval":"month","key":"plus","name":"Plus","offered":true,"support":"Email"}]}"#
        try Data(old.utf8).write(to: folder.path(SubscriptionPlansStore.fileName))
        let list = try #require(SubscriptionPlansStore(folder: folder.url).load())
        #expect(list.plans.map(\.key) == ["plus"])
        #expect(list.plans[0].includes == ["Everything in Leverage"])
        #expect(list.plans[0].minorUnitsPerMajor == 100)
        #expect(list.plans[0].features.settings.isEmpty)
        #expect(list.features.isEmpty)
        #expect(list.noSubscription == nil)
    }

    @Test("the plan list is kept in subscription-plans.json, mode 0600, and a new store reads it back")
    func plansRoundTrip() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription-plans")
        #expect(SubscriptionPlansStore(folder: folder.url).load() == nil)
        try SubscriptionPlansStore(folder: folder.url).save(Self.planList)
        #expect(SubscriptionPlansStore(folder: folder.url).load() == Self.planList)
        let written = try Data(contentsOf: folder.path("subscription-plans.json"))
        let object = try #require(JSONSerialization.jsonObject(with: written) as? [String: Any])
        #expect(object["no_subscription"] != nil && object["features"] != nil)
        let plans = try #require(object["plans"] as? [[String: Any]])
        #expect(plans.map { $0["minor_units_per_major"] as? Int } == [100, 1])
        let path = folder.path("subscription-plans.json").path
        #expect(SubscriptionPlansStore.fileName == "subscription-plans.json")
        let mode = try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
        #expect(mode == 0o600)
    }

    @Test("a plan list that cannot be read is no list")
    func plansUnreadable() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription-plans")
        try Data("not json".utf8).write(to: folder.path(SubscriptionPlansStore.fileName))
        #expect(SubscriptionPlansStore(folder: folder.url).load() == nil)
    }
}
