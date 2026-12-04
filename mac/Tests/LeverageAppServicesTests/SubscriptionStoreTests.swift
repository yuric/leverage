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
        #expect(text.contains(#""version":2"#))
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

    @Test("upgrading sets the released file aside unchanged, and adopts it only for the account this workspace was linked to")
    func upgrade() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.legacyFileName))
        let store = SubscriptionStore(folder: folder.url)
        store.setAsideEarlierBuild(linkedTo: Self.owner)
        #expect(!FileManager.default.fileExists(atPath: folder.path(SubscriptionStore.legacyFileName).path))
        let aside = folder.path(SubscriptionStore.setAsideName)
        #expect(try Data(contentsOf: aside) == Self.releasedFile)
        let released = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: Self.releasedFile)
        #expect(store.kept(account: Self.owner) == released, "the linked account's subscription is known at once")
        #expect(store.kept(account: Self.other) == nil, "unknown to any other account")
        #expect(store.legacyNotes(for: Self.due, account: Self.owner).map(\.text) == ["made-up note"])
        #expect(store.legacyNotes(for: Self.due, account: Self.owner).map(\.text) == ["made-up note"],
                "the same account may ask again")
        #expect(SubscriptionStore(folder: folder.url).legacyNotes(for: Self.due, account: Self.other).isEmpty)
        #expect(try Data(contentsOf: aside) == Self.releasedFile)
    }

    @Test("an account with the very same payment that asks first gets nothing: matching fields are no evidence of owner")
    func samePaymentOtherAccountFirst() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.legacyFileName))
        let store = SubscriptionStore(folder: folder.url)
        store.setAsideEarlierBuild(linkedTo: Self.owner)
        #expect(store.legacyNotes(for: Self.due, account: Self.other).isEmpty)
        try store.save(SubscriptionSnapshot(.paymentDue(Self.due)), account: Self.other)
        #expect(store.load(account: Self.other).localNotes.isEmpty)
        #expect(store.legacyNotes(for: Self.due, account: Self.owner).map(\.text) == ["made-up note"],
                "the account linked before the upgrade still has them")
    }

    @Test("with no account linked before the upgrade, the released file stays unassigned and nothing of it is shown")
    func upgradeUnlinked() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.legacyFileName))
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.kept(account: Self.other) == nil)
        store.setAsideEarlierBuild(linkedTo: Self.owner)
        #expect(store.legacyNotes(for: Self.due, account: Self.other).isEmpty)
        #expect(store.legacyNotes(for: Self.due, account: Self.owner).isEmpty, "set aside before any link was known")
        #expect(store.kept(account: Self.owner) == nil)
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.setAsideName)) == Self.releasedFile)
    }

    @Test("rolled back, the released build finds no file; upgrading again keeps both, and merges the notes by id")
    func rollback() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Self.releasedFile.write(to: folder.path(SubscriptionStore.legacyFileName))
        let store = SubscriptionStore(folder: folder.url)
        store.setAsideEarlierBuild(linkedTo: Self.owner)
        try store.save(Self.states[1], account: Self.owner)
        #expect(Self.releasedRead(folder) == .none)
        // The released build reads the service and writes its own file
        // again, and the owner adds a second note to the payment still due.
        var rolledBack = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: Self.releasedFile)
        let added = InboxNote(id: UUID(), inboxItemID: rolledBack.localNotes[0].inboxItemID, text: "added after rollback",
                              createdAt: Self.later)
        rolledBack.localNotes.append(added)
        let rolledBackFile = try JSONEncoder.subscription.encode(rolledBack)
        try rolledBackFile.write(to: folder.path(SubscriptionStore.legacyFileName))
        let again = SubscriptionStore(folder: folder.url)
        again.setAsideEarlierBuild(linkedTo: Self.owner)
        #expect(again.load(account: Self.owner) == Self.states[1])
        #expect(try Data(contentsOf: folder.path(SubscriptionStore.setAsideName)) == Self.releasedFile)
        let second = folder.path(SubscriptionStore.setAsideName.replacingOccurrences(of: ".json", with: "-2.json"))
        #expect(try Data(contentsOf: second) == rolledBackFile)
        #expect(again.legacyNotes(for: Self.due, account: Self.owner).map(\.text) == ["made-up note", "added after rollback"])
        #expect(again.legacyNotes(for: Self.due, account: Self.other).isEmpty)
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
