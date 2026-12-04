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
        Data(#"{"version":2,"accounts":{"\#(owner.uuidString.lowercased())":\#(snapshot)}}"#.utf8)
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

    /// A version 2 file, as #275, #292 and #296 wrote it, holding `snapshot` for `owner`.
    static func versionTwo(_ snapshot: SubscriptionSnapshot, markers: String = "") throws -> Data {
        let entry = String(decoding: try JSONEncoder.subscription.encode(snapshot), as: UTF8.self)
        return Data(#"{\#(markers)"accounts":{"\#(owner.uuidString.lowercased())":\#(entry)},"version":2}"#.utf8)
    }

    /// The failed payment the service reports for the owner, which is not
    /// the released file's: another amount.
    static let ownersDue = SubscriptionPaymentDue(plan: .pro, amountCents: 10_000, declinedOn: day, payBy: later)

    @Test("a version 2 file hides the notes taken from the released file, and keeps the account's own")
    func importedNotesHidden() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.setAsideName))
        var entry = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        entry.localNotes = [Self.importedNote, Self.authoredNote]
        let original = try Self.versionTwo(entry)
        try original.write(to: folder.path(SubscriptionStore.fileName))
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.kept(account: Self.owner)?.localNotes == [Self.authoredNote])
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.fileName)) == original, "a read writes nothing")

        // The next save sets the version 2 file aside unchanged and writes version 3.
        try store.save(Self.states[1], account: Self.other)
        #expect(try Data(contentsOf: folder.path("subscription-accounts-v2.json")) == original)
        let text = String(decoding: try Data(contentsOf: folder.path(SubscriptionStore.fileName)), as: UTF8.self)
        #expect(text.contains(#""version":3"#))
        #expect(!text.contains(Self.importedNote.id.uuidString.lowercased()))
        let again = SubscriptionStore(folder: folder.url)
        #expect(again.kept(account: Self.owner)?.localNotes == [Self.authoredNote])
        #expect(again.kept(account: Self.other) == Self.states[1])
    }

    @Test("a version 2 entry that is the released file's snapshot, with a note added, is not shown")
    func importedSnapshotHidden() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.setAsideName))
        var entry = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: Self.releasedFile)
        entry.localNotes.append(Self.authoredNote)
        try Self.versionTwo(entry, markers: #""legacy_owners":{"subscription-v1.json":"\#(Self.owner.uuidString.lowercased())"},"#)
            .write(to: folder.path(SubscriptionStore.fileName))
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
            .write(to: folder.path(SubscriptionStore.fileName))
        #expect(SubscriptionStore(folder: folder.url).kept(account: Self.owner) == nil)
    }

    @Test("a set-aside file that cannot be read hides every version 2 entry")
    func unreadableArchiveHidesAll() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let archive = folder.path(SubscriptionStore.setAsideName)
        try Self.releasedFile.write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: archive.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path) }
        try Self.versionTwo(Self.states[1]).write(to: folder.path(SubscriptionStore.fileName))
        #expect(SubscriptionStore(folder: folder.url).kept(account: Self.owner) == nil)
    }

    @Test("a version 2 file with no set-aside file reads as it was written")
    func versionTwoWithoutArchive() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        var entry = SubscriptionSnapshot(.paymentDue(Self.ownersDue))
        entry.localNotes = [Self.authoredNote]
        try Self.versionTwo(entry).write(to: folder.path(SubscriptionStore.fileName))
        #expect(SubscriptionStore(folder: folder.url).kept(account: Self.owner) == entry)
    }

    @Test("saving reports whether the account already held that failed payment")
    func keepReportsHeldPayment() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let store = SubscriptionStore(folder: folder.url)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner).heldPayment == false)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.owner).heldPayment)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.other).heldPayment == false)
        #expect(try store.keep(SubscriptionSnapshot(.paymentDue(Self.otherDue)), account: Self.owner).heldPayment == false)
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
        try Data(#"{"version":2,"accounts":{"\#(other)":{"status":"gold","future":[1,2]}}}"#.utf8).write(to: file)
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
