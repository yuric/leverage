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

    // MARK: the version 2 file of source builds between the releases

    static let importedNote = InboxNote(
        id: UUID(uuidString: "7C0E6B0A-2B4D-4F55-9E7A-2D3C4B5A6F70")!, inboxItemID: UUID(uuidString: "5B5C61B0-0000-4000-8000-000000000018")!,
        text: "made-up note", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    static let authoredNote = InboxNote(
        id: UUID(uuidString: "11111111-2222-4333-8444-555555555555")!, inboxItemID: UUID(uuidString: "5B5C61B0-0000-4000-8000-000000000018")!,
        text: "made-up note of this account", createdAt: Date(timeIntervalSince1970: 1_800_100_000))

    /// The file of the source builds of #275, #292 and #296, which wrote version 2.
    static let versionTwoFile = "subscription-accounts.json"

    /// A version 2 file, as those builds wrote it, holding `snapshot` for `owner`.
    static func versionTwo(_ snapshot: SubscriptionSnapshot, markers: String = "") throws -> Data {
        let entry = String(decoding: try JSONEncoder.subscription.encode(snapshot), as: UTF8.self)
        return Data(#"{\#(markers)"accounts":{"\#(owner.uuidString.lowercased())":\#(entry)},"version":2}"#.utf8)
    }

    /// A failed payment that is not the released file's: another plan and amount.
    static let ownersDue = SubscriptionPaymentDue(plan: .pro, amountCents: 10_000, declinedOn: day, payBy: later)

    // Decided on #301: no released build wrote version 2, so nothing of it
    // is read. Its notes may be another account's (an earlier source build
    // gave the released file's notes to an account), and nothing in the
    // file says whose a note is.
    @Test("a version 2 file is moved aside unchanged at once and never read: none of its state or notes is shown, kept or counted, with or without its markers",
          arguments: ["", #""legacy_claims":{"subscription-v1.json":"5b9144b7-3c5f-4425-90e9-11bf3c65521a"},"#])
    func versionTwoIsNeverRead(markers: String) throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        var entry = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        entry.localNotes = [Self.importedNote, Self.authoredNote]
        let original = try Self.versionTwo(entry, markers: markers)
        try original.write(to: folder.path(Self.versionTwoFile))

        let store = SubscriptionStore(folder: folder.url)
        #expect(!FileManager.default.fileExists(atPath: folder.path(Self.versionTwoFile).path), "at once, before any read or save")
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.versionTwoOriginalName)) == original)
        #expect(store.kept(account: Self.owner) == nil)

        // The service answers the very payment the notes are on: none comes back.
        let kept = try store.keep(SubscriptionSnapshot(.paymentDue(Self.ownersDue)), account: Self.owner)
        #expect(kept.snapshot.localNotes.isEmpty)
        #expect(kept.news == .new, "version 2 is no history either")
        let text = String(decoding: try Data(contentsOf: folder.path(SubscriptionStore.fileName)), as: UTF8.self)
        #expect(!text.contains(Self.importedNote.id.uuidString.lowercased()))
        #expect(!text.contains(Self.authoredNote.id.uuidString.lowercased()))
        #expect(!FileManager.default.fileExists(atPath: folder.path(Self.versionTwoFile).path), "nothing is written there")
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.versionTwoOriginalName)) == original)
    }

    @Test("a version 2 file that cannot be read, is not whole or cannot be moved changes nothing: a failed payment is still announced")
    func brokenVersionTwoBlocksNothing() throws {
        let due = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        // Half a file.
        let half = try TemporaryFolder(prefix: "leverage-subscription")
        let whole = try Self.versionTwo(due)
        try whole.prefix(whole.count / 2).write(to: half.path(Self.versionTwoFile))
        #expect(try SubscriptionStore(folder: half.url).keep(due, account: Self.owner).news == .new)

        // The name it is moved to is taken by a folder: the next free name.
        let taken = try TemporaryFolder(prefix: "leverage-subscription")
        try whole.write(to: taken.path(Self.versionTwoFile))
        try FileManager.default.createDirectory(at: taken.path(SubscriptionStore.versionTwoOriginalName), withIntermediateDirectories: false)
        let store = SubscriptionStore(folder: taken.url)
        #expect(store.kept(account: Self.owner) == nil)
        #expect(try store.keep(due, account: Self.owner).news == .new)
        #expect(try Data(contentsOf: taken.path("subscription-accounts-v2-original-2.json")) == whole)

        // Moved aside before and unreadable now.
        let locked = try TemporaryFolder(prefix: "leverage-subscription")
        let aside = locked.path(SubscriptionStore.versionTwoOriginalName)
        try whole.write(to: aside)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: aside.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: aside.path) }
        #expect(try SubscriptionStore(folder: locked.url).keep(due, account: Self.owner).news == .new)
    }

    // MARK: one failed payment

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

    // The released build's file, set aside, cannot be read: it is unknown,
    // never taken for a file that holds nothing. The question is kept
    // across restarts, and the file answers it once it can be read.
    @Test("a failed payment kept while the released build's file cannot be read is undecided across restarts, and that file answers it once it can be read",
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
        // Finding 6 of the fifth review of #301: the snapshot and its
        // question are one read's answer.
        let due = heldThere ? Self.due : Self.ownersDue
        #expect(SubscriptionStore(folder: folder.url).held(account: Self.owner) == SubscriptionHeld(snapshot: asked, undecided: due))
        #expect(SubscriptionStore(folder: folder.url).held(account: UUID()) == nil)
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
    @Test("version 3 has a file of its own: a version 2 build's save in between leaves it, and that build's file is moved aside again, unread")
    func versionThreeSurvivesRollback() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        var noted = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        noted.localNotes = [Self.authoredNote]
        let store = SubscriptionStore(folder: folder.url)
        try store.save(noted, account: Self.owner)
        try store.save(Self.states[1], account: Self.other)
        // A source build of #296 runs and saves the other account's subscription.
        try Self.versionTwoBuildSave(Self.states[3], account: Self.other, in: folder)
        let upgraded = SubscriptionStore(folder: folder.url)
        #expect(upgraded.kept(account: Self.owner) == noted, "the version 3 notes are read again")
        #expect(upgraded.kept(account: Self.other) == Self.states[1], "that build's save is not taken in")
        #expect(!FileManager.default.fileExists(atPath: folder.path(Self.versionTwoFile).path))
        #expect(FileManager.default.fileExists(atPath: folder.path(SubscriptionStore.versionTwoOriginalName).path))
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

    // MARK: no write drops a note

    private static func noted(_ due: SubscriptionPaymentDue, _ text: String) -> SubscriptionSnapshot {
        var snapshot = SubscriptionSnapshot(.paymentDue(due))
        snapshot.localNotes = [InboxNote(id: UUID(), inboxItemID: UUID(), text: text, createdAt: day)]
        return snapshot
    }

    // The sixth review of #301, as a class: the owner's notes exist in
    // this file alone, and whatever is kept over them, a read, a plan
    // change's answer or a cancel's, the store carries them itself.
    @Test("a snapshot kept over a failed payment with notes drops none of them: they come back with that payment, which is not new again")
    func noWriteDropsANote() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let store = SubscriptionStore(folder: folder.url)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner).news == .new)
        let noted = Self.noted(Self.due, "made-up note")
        try store.save(noted, account: Self.owner)
        // An answer of before the failure, a plan change's or a cancel's.
        #expect(try store.save(Self.states[1], account: Self.owner).localNotes.isEmpty)
        // Another failed payment: the notes are not its.
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.otherDue)), account: Self.owner).snapshot.localNotes.isEmpty)
        // And for another account they are never given.
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.other).snapshot.localNotes.isEmpty)

        let again = try SubscriptionStore(folder: folder.url).keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner)
        #expect(again.snapshot.localNotes == noted.localNotes)
        #expect(again.news == .known, "it was held, and announced, before")
        #expect(SubscriptionStore(folder: folder.url).load(account: Self.owner).localNotes == noted.localNotes)
    }

    // Finding 3 of the sixth review of #301: one field of the account's
    // own entry cannot be read; its notes can.
    @Test("an entry with one field this build cannot read is not replaced by less: the file is copied aside unchanged and its notes are kept",
          arguments: [true, false])
    func undecodableEntryKeepsItsNotes(nextIsThePayment: Bool) throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let entry = String(decoding: Self.releasedFile, as: UTF8.self)
            .replacingOccurrences(of: #""declined_on":"2027-01-15T08:00:00Z""#, with: #""declined_on":"not a date""#)
        let before = Self.file(entry)
        try before.write(to: folder.path(SubscriptionStore.fileName))
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.kept(account: Self.owner) == nil, "unknown")

        let next = nextIsThePayment ? SubscriptionSnapshot(.paymentDue(Self.due)) : Self.states[1]
        let kept = try store.save(next, account: Self.owner)
        #expect(kept.localNotes.map(\.text) == (nextIsThePayment ? ["made-up note"] : []))
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.unreadableEntryName)) == before, "every byte of it")
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: folder.path(SubscriptionStore.fileName))) as? [String: Any])
        let parts = try #require((object[SubscriptionStore.unreadableKey] as? [String: Any])?[Self.owner.uuidString.lowercased()] as? [[String: Any]])
        #expect(parts.first?[SubscriptionStore.partKey] as? String == "snapshot")
        let written = try #require(parts.first?[SubscriptionStore.valueKey] as? [String: Any])
        #expect((written["local_notes"] as? [[String: Any]])?.first?["text"] as? String == "made-up note")

        // The next failed payment kept has them, once, across restarts.
        let later = try SubscriptionStore(folder: folder.url).save(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner)
        #expect(later.localNotes.map(\.text) == ["made-up note"])
        #expect(try SubscriptionStore(folder: folder.url).save(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner)
            .localNotes.count == 1)
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: folder.url.path))
        #expect(names == [SubscriptionStore.fileName, SubscriptionStore.unreadableEntryName], "copied aside once")
    }

    /// A note as the file holds it, with a text of its own.
    private static func writtenNote(_ text: String) -> String {
        #"{"created_at":"2027-01-15T08:00:00Z","id":"7c0e6b0a-2b4d-4f55-9e7a-2d3c4b5a6f70","#
            + #""inbox_item_id":"5b5c61b0-0000-4000-8000-000000000018","text":"\#(text)"}"#
    }

    private static let writtenPayment =
        #"{"amount_cents":2000,"declined_on":"2027-01-15T08:00:00Z","pay_by":"2027-01-29T08:00:00Z","plan":"plus"}"#

    /// Version 3 files in which one part of `owner`'s is there and cannot
    /// be decoded, each holding the text "only copy" in that part. The
    /// account's snapshot itself decodes in all but the first.
    static let malformed: [String: String] = {
        let id = owner.uuidString.lowercased()
        let active = #"{"plan":"plus","renews_on":"2027-02-15T00:00:00Z","status":"active"}"#
        let note = writtenNote("only copy")
        let entry = #"{"notes":[\#(note)],"payment":\#(writtenPayment)}"#
        func file(snapshot: String = active, _ rest: String) -> String {
            #"{"accounts":{"\#(id)":\#(snapshot)},\#(rest)"version":3}"#
        }
        return [
            "a note of the snapshot": file(snapshot: #"{"local_notes":[\#(note),{"text":7}],"payment_due":\#(writtenPayment),"status":"payment_due"}"#, ""),
            // The seventh review's example: the history is one payment, not a list of them.
            "the history is an object": file(#""earlier":{"\#(id)":\#(entry)},"#),
            "the history is a text": file(#""earlier":{"\#(id)":"only copy"},"#),
            "one payment of the history": file(#""earlier":{"\#(id)":[{"notes":[\#(note)],"payment":{"plan":7}}]},"#),
            "a note of one payment of the history": file(#""earlier":{"\#(id)":[{"notes":[\#(note),7],"payment":\#(writtenPayment)}]},"#),
            "the undecided payment": file(#""undecided":{"\#(id)":{"plan":"plus","why":"only copy"}},"#),
            "the whole history section": file(#""earlier":[\#(entry)],"#),
            "the whole undecided section": file(#""undecided":"only copy","#),
            "the section of parts kept as written": file(#""unreadable":["only copy"],"earlier":{"\#(id)":7},"#),
            "that account's list of parts kept as written": file(#""unreadable":{"\#(id)":"only copy"},"earlier":{"\#(id)":7},"#),
        ]
    }()

    // Finding 2 of the seventh review of #301, as a class: whatever part
    // of the account's is there and cannot be decoded, a save to that
    // same account neither reads it as missing nor writes over it.
    @Test("a part that is there and cannot be decoded is never read as missing: a save to that account copies the file aside unchanged and carries the part as written",
          arguments: malformed.keys.sorted())
    func malformedPartIsNeverReadAsMissing(part: String) throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let before = Data(try #require(Self.malformed[part]).utf8)
        let live = folder.path(SubscriptionStore.fileName)
        try before.write(to: live)
        let store = SubscriptionStore(folder: folder.url)

        try store.save(Self.states[4], account: Self.owner)
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.unreadableEntryName)) == before, "every byte of it")
        #expect(String(decoding: try Data(contentsOf: live), as: UTF8.self).contains("only copy"), "still in the file in use")
        #expect(SubscriptionStore(folder: folder.url).load(account: Self.owner) == Self.states[4])

        // Later saves, of any state, carry it on, and copy nothing more.
        try SubscriptionStore(folder: folder.url).save(SubscriptionSnapshot(.paymentDue(Self.otherDue)), account: Self.owner)
        try SubscriptionStore(folder: folder.url).save(Self.states[1], account: Self.owner)
        try SubscriptionStore(folder: folder.url).save(Self.states[1], account: Self.other)
        #expect(String(decoding: try Data(contentsOf: live), as: UTF8.self).contains("only copy"))
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: folder.url.path))
        #expect(names == [SubscriptionStore.fileName, SubscriptionStore.unreadableEntryName], "copied aside once")
    }

    @Test("the notes that can be read from a history that cannot be decoded are given to the next failed payment kept, once")
    func notesOfAMalformedHistory() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Data(try #require(Self.malformed["the history is an object"]).utf8).write(to: folder.path(SubscriptionStore.fileName))
        let store = SubscriptionStore(folder: folder.url)
        #expect(try store.save(Self.states[1], account: Self.owner).localNotes.isEmpty)
        #expect(try store.save(SubscriptionSnapshot(.paymentDue(Self.otherDue)), account: Self.owner).localNotes.map(\.text) == ["only copy"])
        #expect(try store.save(Self.states[1], account: Self.owner).localNotes.isEmpty)
        #expect(try store.save(SubscriptionSnapshot(.paymentDue(Self.ownersDue)), account: Self.owner).localNotes.isEmpty, "once")
        #expect(try store.save(SubscriptionSnapshot(.paymentDue(Self.otherDue)), account: Self.owner).localNotes.map(\.text) == ["only copy"])
    }

    @Test("a key of the file this build does not know is written back as it was")
    func unknownKeyKept() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let live = folder.path(SubscriptionStore.fileName)
        try Data(#"{"accounts":{},"later_build":{"kept":[1,2]},"version":3}"#.utf8).write(to: live)
        try SubscriptionStore(folder: folder.url).save(Self.states[1], account: Self.owner)
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: live)) as? [String: Any])
        #expect((object["later_build"] as? [String: Any])?["kept"] as? [Int] == [1, 2])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == [SubscriptionStore.fileName])
    }

    @Test("a question that is there and cannot be read is still a question of the failed payment kept")
    func unreadableQuestionIsStillAsked() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let id = Self.owner.uuidString.lowercased()
        let held = #"{"payment_due":\#(Self.writtenPayment),"status":"payment_due"}"#
        try Data(#"{"accounts":{"\#(id)":\#(held)},"undecided":{"\#(id)":{"plan":7}},"version":3}"#.utf8)
            .write(to: folder.path(SubscriptionStore.fileName))
        let store = SubscriptionStore(folder: folder.url)
        let payment = try #require(store.kept(account: Self.owner)?.paymentDue)
        #expect(store.undecidedPayment(account: Self.owner) == payment)
        // No set-aside file holds it: announced, once.
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(payment)), account: Self.owner).news == .new)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(payment)), account: Self.owner).news == .known)
    }

    // Finding 5 of the seventh review of #301: the service names the
    // invoice, so two invoices that agree in everything else are two
    // payments, in the file as anywhere.
    @Test("two invoices of the same plan, amount and dates share no notes and are each announced; one invoice whose dates moved is one payment")
    func invoicesAreToldApart() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let store = SubscriptionStore(folder: folder.url)
        func due(_ invoice: String?, declined: Date = Self.day) -> SubscriptionPaymentDue {
            SubscriptionPaymentDue(
                plan: .plus, amountCents: 2000, currency: "usd", declinedOn: declined, payBy: declined.addingTimeInterval(14 * 86_400),
                invoiceID: invoice)
        }
        #expect(try store.keep(Self.noted(due("in_made_up_1"), "made-up note"), account: Self.owner).news == .new)
        let second = try store.keep(SubscriptionSnapshot(.paymentDue(due("in_made_up_2"))), account: Self.owner)
        #expect(second.news == .new && second.snapshot.localNotes.isEmpty)
        // The first again, its first failure moved a month earlier.
        let moved = try SubscriptionStore(folder: folder.url)
            .keep(SubscriptionSnapshot(.paymentDue(due("in_made_up_1", declined: Self.day.addingTimeInterval(-30 * 86_400)))), account: Self.owner)
        #expect(moved.news == .known && moved.snapshot.localNotes.map(\.text) == ["made-up note"])
        #expect(SubscriptionStore(folder: folder.url).kept(account: Self.owner)?.paymentDue?.invoiceID == "in_made_up_1")
        // A payment kept before the service named its invoice is the one
        // the service now names, by the earlier comparison.
        try store.save(SubscriptionSnapshot(.paymentDue(due(nil))), account: Self.other)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(due("in_made_up_3"))), account: Self.other).news == .known)
    }

    // Finding 1 of the eighth review of #301: a failed payment kept
    // before the service named its invoice goes to the history, and the
    // service then names it as invoice A. The history's entry is A's from
    // then on, so invoice B, of the same plan, amount and dates, matches
    // neither it nor the note written on A.
    @Test("a history entry matched to a payment the service names by its invoice is that invoice's alone: another invoice with the same amounts and dates is announced and gets none of its notes")
    func historyEntryIsBoundToItsInvoice() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let store = SubscriptionStore(folder: folder.url)
        func due(_ invoice: String?) -> SubscriptionPaymentDue {
            SubscriptionPaymentDue(
                plan: .plus, amountCents: 2000, currency: "usd", declinedOn: Self.day, payBy: Self.later, invoiceID: invoice)
        }
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(due(nil))), account: Self.owner).news == .new)
        try store.save(Self.states[1], account: Self.owner)
        // The same decline, now named.
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(due("in_made_up_a"))), account: Self.owner).news == .known)
        try store.save(Self.noted(due("in_made_up_a"), "made-up note on A"), account: Self.owner)

        let other = try SubscriptionStore(folder: folder.url).keep(SubscriptionSnapshot(.paymentDue(due("in_made_up_b"))), account: Self.owner)
        #expect(other.news == .new, "B was never announced")
        #expect(other.snapshot.localNotes.isEmpty, "A's note is not B's")
        try store.save(Self.states[1], account: Self.owner)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(due("in_made_up_b"))), account: Self.owner).snapshot.localNotes.isEmpty)
        let again = try store.keep(SubscriptionSnapshot(.paymentDue(due("in_made_up_a"))), account: Self.owner)
        #expect(again.news == .known && again.snapshot.localNotes.map(\.text) == ["made-up note on A"])
    }

    // Finding 2 of the eighth review of #301: the entry decodes, but its
    // status says there is no failed payment while it holds one, with
    // the owner's note.
    @Test("an entry whose status disagrees with the failed payment and notes it holds is not believed: it is copied aside and carried as written",
          arguments: ["none", "active"])
    func inconsistentEntryIsNotReadable(status: String) throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let live = folder.path(SubscriptionStore.fileName)
        let entry = #"{"local_notes":[\#(Self.writtenNote("only copy"))],"payment_due":\#(Self.writtenPayment),"#
            + #""plan":"plus","renews_on":"2027-02-15T00:00:00Z","status":"\#(status)"}"#
        let before = Self.file(entry)
        try before.write(to: live)
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.kept(account: Self.owner) == nil, "unknown")

        #expect(try store.save(Self.states[1], account: Self.owner).localNotes.isEmpty)
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.unreadableEntryName)) == before, "every byte of it")
        #expect(String(decoding: try Data(contentsOf: live), as: UTF8.self).contains("only copy"))
        #expect(try store.save(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner).localNotes.map(\.text) == ["only copy"])
        #expect(SubscriptionStore(folder: folder.url).load(account: Self.owner).localNotes.map(\.text) == ["only copy"])
    }

    // Finding 4 of the eighth review of #301.
    @Test("a question that cannot be read goes with the failed payment it was kept beside: after another state, that payment is still announced once")
    func unreadableQuestionGoesWithItsPayment() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let id = Self.owner.uuidString.lowercased()
        let held = #"{"payment_due":\#(Self.writtenPayment),"status":"payment_due"}"#
        try Data(#"{"accounts":{"\#(id)":\#(held)},"undecided":{"\#(id)":{"plan":7}},"version":3}"#.utf8)
            .write(to: folder.path(SubscriptionStore.fileName))
        let store = SubscriptionStore(folder: folder.url)
        let payment = try #require(store.kept(account: Self.owner)?.paymentDue)
        #expect(try store.keep(Self.states[1], account: Self.owner).news == .known)
        #expect(try SubscriptionStore(folder: folder.url).keep(SubscriptionSnapshot(.paymentDue(payment)), account: Self.owner).news == .new)
        #expect(try store.keep(Self.states[1], account: Self.owner).news == .known)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(payment)), account: Self.owner).news == .known, "once")
    }

    // Finding 4 of the seventh review of #301: the question goes where
    // its payment goes.
    @Test("a failed payment whose announcement is undecided keeps its question while another state is kept over it, and is announced once when it comes back",
          arguments: [true, false])
    func questionGoesWithItsPayment(heldThere: Bool) throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let archive = folder.path(SubscriptionStore.setAsideName)
        try Self.releasedFile.write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: archive.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path) }
        let asked = SubscriptionSnapshot(.paymentDue(heldThere ? Self.due : Self.ownersDue))
        let store = SubscriptionStore(folder: folder.url)
        #expect(try store.keep(asked, account: Self.owner).news == .unknown)
        // An active state is kept over it, then another failed payment.
        #expect(try store.keep(Self.states[1], account: Self.owner).news == .known)
        #expect(store.undecidedPayment(account: Self.owner) == nil)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.otherDue)), account: Self.owner).news == .unknown)
        // It comes back while the file still cannot be read: undecided still.
        #expect(try SubscriptionStore(folder: folder.url).keep(asked, account: Self.owner).news == .unknown)
        #expect(try store.keep(Self.states[1], account: Self.owner).news == .known)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        let decided = SubscriptionStore(folder: folder.url)
        #expect(try decided.keep(asked, account: Self.owner).news == (heldThere ? .known : .new))
        #expect(try decided.keep(Self.states[1], account: Self.owner).news == .known)
        #expect(try decided.keep(asked, account: Self.owner).news == .known, "decided once")
        // The other payment's question went with it too.
        #expect(try decided.keep(SubscriptionSnapshot(.paymentDue(Self.otherDue)), account: Self.owner).news == .new)
        #expect(try decided.keep(SubscriptionSnapshot(.paymentDue(Self.otherDue)), account: Self.owner).news == .known)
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
