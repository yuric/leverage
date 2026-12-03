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

    @Test("Stripe's billing unit, not the locale's display digits, scales an amount")
    func billingUnits() {
        let clock = Fixture.clock
        // Foundation shows ISK without decimals, but Stripe bills 5 ISK as 500.
        let krona = SubscriptionCopy.money(cents: 500, currency: "isk", clock: clock)
        #expect(krona.contains("5") && !krona.contains("500"), "\(krona)")
        #expect(SubscriptionCopy.money(cents: 1500, currency: "krw", clock: clock) == "₩1,500")
        #expect(SubscriptionCopy.money(cents: 1500, currency: "bhd", clock: clock).hasSuffix("1.500"))
    }

    @Test("the zero-decimal list is the account service's, and reads from it when the source is at hand")
    func zeroDecimalMirror() throws {
        let expected = ["bif", "clp", "djf", "gnf", "jpy", "kmf", "krw", "mga", "pyg", "rwf", "ugx", "vnd", "vuv", "xaf", "xof", "xpf"]
        #expect(SubscriptionCopy.zeroDecimalCurrencies == Set(expected))
        let plan = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("accounts/app/models/plan.rb")
        guard let source = try? String(contentsOf: plan, encoding: .utf8) else { return }
        let line = try #require(source.split(separator: "\n").first { $0.contains("ZERO_DECIMAL =") })
        let listed = line.split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count == 3 && $0 == $0.lowercased() }
        #expect(Set(listed) == Set(expected))
    }

    @Test("the smallest and largest amounts a payment can hold are shown, not trapped on")
    func extremes() {
        let clock = Fixture.clock
        #expect(!SubscriptionCopy.money(cents: Int.min, currency: "usd", clock: clock).isEmpty)
        #expect(!SubscriptionCopy.money(cents: Int.max, currency: "jpy", clock: clock).isEmpty)
    }

    @Test("the next payment shows every preview the service supplies, in its own currency (FR-012)")
    func nextPaymentCurrencies() {
        let clock = Fixture.clock
        let yen = SubscriptionPlanDetails(key: "plus", name: "Plus", amountCents: 1500, currency: "jpy", minorUnitsPerMajor: 1)
        let day = Fixture.day("2027-02-15")
        func line(_ payment: SubscriptionNextPayment?) -> String {
            SubscriptionCopy.nextPaymentLine(.plus, plans: [yen], payment: payment, on: day, clock: clock)
        }
        #expect(line(SubscriptionNextPayment(amountCents: 1650, currency: "jpy")) == "¥1,650 on February 15, 2027")
        #expect(line(SubscriptionNextPayment(amountCents: 1999, currency: "eur")) == "€19.99 on February 15, 2027")
        #expect(line(nil) == "¥1,500 on February 15, 2027")
    }
}
