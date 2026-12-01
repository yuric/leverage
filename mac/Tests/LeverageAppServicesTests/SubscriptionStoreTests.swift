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

    @Test("every state written is read back by a new store on the same folder")
    func survivesTheApp() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        for state in Self.states {
            try SubscriptionStore(folder: folder.url).save(state)
            #expect(SubscriptionStore(folder: folder.url).load() == state)
        }
    }

    @Test("a missing file, a missing folder, an empty file and a file of anything else read as no subscription")
    func unreadableReadsAsNone() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let store = SubscriptionStore(folder: folder.url)
        #expect(store.load() == .none)
        #expect(SubscriptionStore(folder: folder.path("not", "there")).load() == .none)
        try store.save(SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.day)))
        let file = folder.path(SubscriptionStore.fileName)
        try Data().write(to: file)
        #expect(store.load() == .none)
        try Data(#"{"status":"gold"}"#.utf8).write(to: file)
        #expect(store.load() == .none)
        try Data(#"{"status":"active","plan":"platinum","renews_on":"2027-01-15T00:00:00Z"}"#.utf8).write(to: file)
        #expect(store.load() == .none)
    }

    @Test("the file is made in a folder that was not there, only the owner can read it, and it holds no event")
    func privateFile() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let nested = folder.path("support")
        try SubscriptionStore(folder: nested).save(Self.states[2])
        let path = nested.appendingPathComponent(SubscriptionStore.fileName).path
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        let text = String(decoding: try #require(FileManager.default.contents(atPath: path)), as: UTF8.self)
        #expect(text.contains(#""status":"payment_due""#))
        #expect(text.contains(#""plan":"pro""#))
    }

    @Test("a state that cannot be written throws and keeps the one that was there")
    func failedWriteKeepsTheOldState() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        let store = SubscriptionStore(folder: folder.url)
        try store.save(Self.states[1])
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.url.path) }
        #expect(throws: SubscriptionStoreError.self) { try store.save(.none) }
        #expect(store.load() == Self.states[1])
    }

    @Test("of the payment method the file keeps the summary of FR-016 and nothing more")
    func paymentSummaryOnly() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try SubscriptionStore(folder: folder.url).save(Self.states[1])
        let path = folder.path(SubscriptionStore.fileName).path
        let data = try #require(FileManager.default.contents(atPath: path))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let method = try #require(object["payment_method"] as? [String: Any])
        #expect(Set(method.keys) == ["kind", "brand", "last4", "exp_month", "exp_year"])
        #expect(method["last4"] as? String == "4242")
    }

    @Test("a file written before the payment method was kept still reads")
    func earlierFile() throws {
        let folder = try TemporaryFolder(prefix: "leverage-subscription")
        try Data(#"{"plan":"plus","renews_on":"2027-01-15T00:00:00Z","status":"active"}"#.utf8)
            .write(to: folder.path(SubscriptionStore.fileName))
        let snapshot = SubscriptionStore(folder: folder.url).load()
        #expect(snapshot.state.plan == .plus)
        #expect(snapshot.paymentMethod == nil)
    }
}
