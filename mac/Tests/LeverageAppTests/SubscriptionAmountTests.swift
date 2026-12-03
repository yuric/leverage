import Foundation
import LeverageKit
import Testing

@testable import LeverageApp

/// Every amount the Subscription page shows is divided by its currency's own
/// minor units (FR-012, FR-017): a yen receipt of 1500 is ¥1,500, not ¥15.
@MainActor
@Suite("Subscription amounts by currency")
struct SubscriptionAmountTests {
    typealias Fixture = SubscriptionModelTests

    static func receipt(_ cents: Int, _ currency: String, plan: SubscriptionPlan? = nil) -> SubscriptionReceipt {
        SubscriptionReceipt(
            id: "in_test", paidOn: Fixture.day("2027-01-15"), amountCents: cents, currency: currency, plan: plan,
            url: URL(string: "https://invoice.stripe.com/i/test")!)
    }

    static func due(currency: String?, cents: Int = 1500) -> SubscriptionPaymentDue {
        SubscriptionPaymentDue(
            plan: .plus, amountCents: cents, currency: currency, declinedOn: Fixture.day("2026-12-15"),
            payBy: Fixture.day("2026-12-29"))
    }

    @Test("money divides by the currency's own minor units")
    func money() {
        let clock = Fixture.clock
        #expect(SubscriptionCopy.money(cents: 1500, currency: "jpy", clock: clock) == "¥1,500")
        #expect(SubscriptionCopy.money(cents: 2000, currency: "usd", clock: clock) == "$20.00")
        #expect(SubscriptionCopy.money(cents: 1500, currency: "kwd", clock: clock).hasSuffix("1.500"))
        #expect(SubscriptionCopy.money(cents: 1999, currency: "eur", clock: clock) == "€19.99")
    }

    @Test("a receipt in yen or dinars shows its true amount")
    func receipts() {
        let clock = Fixture.clock
        #expect(SubscriptionCopy.receiptAmount(Self.receipt(1500, "jpy"), plans: Fixture.plans, clock: clock) == "¥1,500")
        #expect(SubscriptionCopy.receiptAmount(Self.receipt(2000, "usd", plan: .plus), plans: Fixture.plans, clock: clock)
            == "$20.00, Plus")
        #expect(SubscriptionCopy.receiptAmount(Self.receipt(1500, "kwd"), plans: Fixture.plans, clock: clock)
            .hasSuffix("1.500"))
    }

    @Test("a declined payment names its amount in its currency, and in dollars when the service gives none")
    func declined() {
        let clock = Fixture.clock
        let yen = Self.due(currency: "jpy")
        #expect(SubscriptionCopy.paymentDueLine(yen, clock: clock) == "¥1,500, declined on December 15, 2026")
        #expect(SubscriptionCopy.paymentFailedBody(yen, plans: Fixture.plans, clock: clock).hasPrefix(
            "¥1,500 for Plus was declined on December 15, 2026."))
        let dinar = Self.due(currency: "kwd")
        #expect(SubscriptionCopy.paymentDueLine(dinar, clock: clock).contains("1.500"))
        let older = Self.due(currency: nil, cents: 2000)
        #expect(SubscriptionCopy.paymentDueLine(older, clock: clock) == "$20.00, declined on December 15, 2026")
        #expect(SubscriptionCopy.paymentFailedBody(older, plans: Fixture.plans, clock: clock).hasPrefix(
            "$20.00 for Plus was declined on December 15, 2026."))
    }

    @Test("a payment due reads with and without a currency, and keeps it when stored")
    func decoding() throws {
        let with = Data(#"{"status":"payment_due","payment_due":{"plan":"plus","amount_cents":1500,"currency":"jpy","declined_on":"2026-12-15T08:00:00Z","pay_by":"2026-12-29T08:00:00Z"}}"#.utf8)
        let without = Data(#"{"status":"payment_due","payment_due":{"plan":"plus","amount_cents":2000,"declined_on":"2026-12-15T08:00:00Z","pay_by":"2026-12-29T08:00:00Z"}}"#.utf8)
        guard case .paymentDue(let a) = try JSONDecoder.subscription.decode(SubscriptionState.self, from: with),
            case .paymentDue(let b) = try JSONDecoder.subscription.decode(SubscriptionState.self, from: without)
        else {
            Issue.record("not a payment due")
            return
        }
        #expect(a.currency == "jpy")
        #expect(b.currency == nil)
        let stored = try JSONEncoder.subscription.encode(SubscriptionState.paymentDue(a))
        #expect(try JSONDecoder.subscription.decode(SubscriptionState.self, from: stored) == .paymentDue(a))
    }
}
