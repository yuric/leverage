import Foundation
import LeverageKit
import Testing

@testable import LeverageApp

/// Every amount the Subscription page shows is in its currency's minor unit
/// as Stripe's API carries it (FR-012, FR-017): a yen receipt of 1500 is
/// ¥1,500, not ¥15, and the same amount reads the same on every line.
@MainActor
@Suite("Subscription amounts by currency")
struct SubscriptionAmountTests {
    typealias Fixture = SubscriptionModelTests

    static let renews = Fixture.day("2027-02-15")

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

    /// A one-plan list as the account service answers it; `units` nil is a
    /// list from before `minor_units_per_major`.
    static func plan(amount: Int, currency: String, units: Int?) throws -> [SubscriptionPlanDetails] {
        let scale = units.map { #","minor_units_per_major":\#($0)"# } ?? ""
        let json = #"{"key":"plus","name":"Plus","amount_cents":\#(amount),"currency":"\#(currency)","interval":"month"\#(scale)}"#
        return [try JSONDecoder().decode(SubscriptionPlanDetails.self, from: Data(json.utf8))]
    }

    static func money(_ cents: Int, _ currency: String) -> String {
        SubscriptionCopy.money(cents: cents, currency: currency, clock: Fixture.clock)
    }

    @Test("an amount is scaled by Stripe's minor units for its currency, not by the locale's display digits")
    func scale() {
        #expect(Self.money(1500, "jpy") == "¥1,500")
        #expect(Self.money(1500, "krw") == "₩1,500")
        #expect(Self.money(2000, "usd") == "$20.00")
        #expect(Self.money(1999, "eur") == "€19.99")
        #expect(Self.money(1500, "kwd") == "KWD\u{A0}15.000")
        // Foundation shows krona and shillings without decimals, yet Stripe's
        // API carries both as two-decimal amounts: 5 ISK is 500.
        #expect(Self.money(500, "isk") == "ISK\u{A0}5")
        #expect(Self.money(500_000, "ugx") == "UGX\u{A0}5,000")
    }

    @Test("a fraction of the major unit is shown, not rounded away, in a currency the locale shows whole")
    func fractions() throws {
        #expect(Self.money(123_456, "huf") == "HUF\u{A0}1,234.56")
        #expect(Self.money(123_450, "huf") == "HUF\u{A0}1,234.50")
        #expect(Self.money(123_400, "huf") == "HUF\u{A0}1,234")
        #expect(SubscriptionCopy.receiptAmount(Self.receipt(123_456, "huf"), plans: [], clock: Fixture.clock)
            == "HUF\u{A0}1,234.56")
        let plans = try Self.plan(amount: 123_456, currency: "huf", units: 100)
        #expect(SubscriptionCopy.nextPaymentLine(
            .plus, plans: plans, payment: SubscriptionNextPayment(amountCents: 123_456, currency: "huf"), on: Self.renews,
            clock: Fixture.clock) == "HUF\u{A0}1,234.56 on February 15, 2027")
        #expect(SubscriptionCopy.nextPaymentLine(.plus, plans: plans, payment: nil, on: Self.renews, clock: Fixture.clock)
            == "HUF\u{A0}1,234.56 on February 15, 2027")
    }

    @Test("a receipt shows its true amount and its plan")
    func receipts() {
        let clock = Fixture.clock
        #expect(SubscriptionCopy.receiptAmount(Self.receipt(1500, "jpy"), plans: Fixture.plans, clock: clock) == "¥1,500")
        #expect(SubscriptionCopy.receiptAmount(Self.receipt(2000, "usd", plan: .plus), plans: Fixture.plans, clock: clock)
            == "$20.00, Plus")
        #expect(SubscriptionCopy.receiptAmount(Self.receipt(1500, "kwd"), plans: Fixture.plans, clock: clock)
            == "KWD\u{A0}15.000")
    }

    @Test("a declined payment names its amount in its currency, and in dollars when the service gives none")
    func declined() {
        let clock = Fixture.clock
        let plans = Fixture.plans
        let yen = Self.due(currency: "jpy")
        #expect(SubscriptionCopy.paymentDueLine(yen, clock: clock) == "¥1,500, declined on December 15, 2026")
        #expect(SubscriptionCopy.paymentFailedBody(yen, plans: plans, clock: clock)
            == "¥1,500 for Plus was declined on December 15, 2026. Update your payment method by December 29, 2026. "
            + "Until then, everything keeps working.")
        let dinar = Self.due(currency: "kwd")
        #expect(SubscriptionCopy.paymentDueLine(dinar, clock: clock)
            == "KWD\u{A0}15.000, declined on December 15, 2026")
        let older = Self.due(currency: nil, cents: 2000)
        #expect(SubscriptionCopy.paymentDueLine(older, clock: clock) == "$20.00, declined on December 15, 2026")
        #expect(SubscriptionCopy.paymentFailedBody(older, plans: plans, clock: clock)
            == "$20.00 for Plus was declined on December 15, 2026. Update your payment method by December 29, 2026. "
            + "Until then, everything keeps working.")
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
        #expect(a == Self.due(currency: "jpy").withDays(from: a))
        #expect(a.currency == "jpy")
        #expect(b.currency == nil)
        let stored = try JSONEncoder.subscription.encode(SubscriptionState.paymentDue(a))
        #expect(try JSONDecoder.subscription.decode(SubscriptionState.self, from: stored) == .paymentDue(a))
    }

    @Test("a payment preview and the plan's price agree on the same amount (FR-012)")
    func previewAgreesWithPrice() throws {
        func lines(_ plans: [SubscriptionPlanDetails], _ cents: Int, _ currency: String) -> [String] {
            [SubscriptionNextPayment(amountCents: cents, currency: currency), nil].map {
                SubscriptionCopy.nextPaymentLine(.plus, plans: plans, payment: $0, on: Self.renews, clock: Fixture.clock)
            }
        }
        // The service keeps a shilling plan's amount whole and says so; Stripe
        // carries the same 5,000 UGX as 500000.
        let shilling = "UGX\u{A0}5,000 on February 15, 2027"
        #expect(lines(try Self.plan(amount: 5000, currency: "ugx", units: 1), 500_000, "ugx") == [shilling, shilling])
        let yen = "¥1,500 on February 15, 2027"
        #expect(lines(try Self.plan(amount: 1500, currency: "jpy", units: 1), 1500, "jpy") == [yen, yen])
    }

    @Test("a plan list from before minor_units_per_major reads as the service that sent it showed it")
    func listWithoutUnits() throws {
        // GET /subscription/plans as the service answered before it named
        // the units (56cfde26), which showed shillings and yen whole and
        // dollars in cents; a list the Mac kept from it has the same shape.
        let old = #"{"plans":["#
            + #"{"key":"plus","name":"Plus","amount_cents":5000,"currency":"ugx","interval":"month","#
            + #""includes":["Everything in Leverage"],"support":"Email","offered":true},"#
            + #"{"key":"pro","name":"Pro","amount_cents":1500,"currency":"jpy","interval":"month","#
            + #""includes":[],"support":"Email","offered":true},"#
            + #"{"key":"starter","name":"Starter","amount_cents":750,"currency":"usd","interval":"month","#
            + #""includes":[],"support":"Email","offered":true}]}"#
        let list = try JSONDecoder().decode(SubscriptionPlanList.self, from: Data(old.utf8))
        #expect(list.plans.map { SubscriptionCopy.price($0, clock: Fixture.clock) } == ["UGX\u{A0}5,000", "¥1,500", "$7.50"])
        // The same price from a list that names its units.
        let named = try Self.plan(amount: 5000, currency: "ugx", units: 1)
        #expect(SubscriptionCopy.price(named[0], clock: Fixture.clock) == "UGX\u{A0}5,000")
    }

    @Test("a plan list's units never scale an amount Stripe reports")
    func listUnitsDoNotScaleStripeAmounts() throws {
        // The service lists shillings with 1 unit per shilling; Stripe
        // carries them in hundredths.
        let kept = try Self.plan(amount: 5000, currency: "ugx", units: 1)
        let clock = Fixture.clock
        #expect(SubscriptionCopy.receiptAmount(Self.receipt(500_000, "ugx", plan: .plus), plans: kept, clock: clock)
            == "UGX\u{A0}5,000, Plus")
        #expect(SubscriptionCopy.nextPaymentLine(
            .plus, plans: kept, payment: SubscriptionNextPayment(amountCents: 500_000, currency: "ugx"), on: Self.renews,
            clock: clock) == "UGX\u{A0}5,000 on February 15, 2027")
        let due = Self.due(currency: "ugx", cents: 500_000)
        #expect(SubscriptionCopy.paymentDueLine(due, clock: clock) == "UGX\u{A0}5,000, declined on December 15, 2026")
        #expect(SubscriptionCopy.paymentFailedBody(due, plans: kept, clock: clock)
            == "UGX\u{A0}5,000 for Plus was declined on December 15, 2026. Update your payment method by December 29, 2026. "
            + "Until then, everything keeps working.")
        // The list's own price is read in the units the list declares.
        #expect(SubscriptionCopy.price(kept[0], clock: clock) == "UGX\u{A0}5,000")
        #expect(SubscriptionCopy.nextPaymentLine(.plus, plans: kept, payment: nil, on: Self.renews, clock: clock)
            == "UGX\u{A0}5,000 on February 15, 2027")
    }

    @Test("the Mac's currency lists are the account service's Plan::ZERO_DECIMAL and STRIPE_HUNDREDTHS")
    func zeroDecimalMatchesService() throws {
        let plan = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("accounts/app/models/plan.rb")
        let source = try String(contentsOf: plan, encoding: .utf8)
        func list(_ name: String) throws -> Set<String> {
            let line = try #require(source.split(separator: "\n").first { $0.contains("\(name) = %w[") })
            let inner = try #require(line.split(separator: "[").last?.split(separator: "]").first)
            return Set(inner.split(separator: " ").map(String.init))
        }
        let whole = try list("ZERO_DECIMAL")
        let hundredths = try list("STRIPE_HUNDREDTHS")
        #expect(SubscriptionPlanDetails.planWholeCurrencies == whole)
        #expect(StripeAmountUnits.zeroDecimalCurrencies == whole.subtracting(hundredths))
        #expect(hundredths == ["ugx"])
        #expect(!StripeAmountUnits.zeroDecimalCurrencies.contains("isk"))
    }

    @Test("the smallest and largest amounts a payment can hold are shown, not trapped on")
    func extremes() {
        #expect(Self.money(Int.min, "usd") == "-$92,233,720,368,547,758.08")
        #expect(Self.money(Int.max, "jpy") == "¥9,223,372,036,854,775,807")
    }

    @Test("the next payment shows every preview the service supplies, in its own currency (FR-012)")
    func nextPaymentCurrencies() throws {
        let yen = try Self.plan(amount: 1500, currency: "jpy", units: 1)
        func line(_ payment: SubscriptionNextPayment?) -> String {
            SubscriptionCopy.nextPaymentLine(.plus, plans: yen, payment: payment, on: Self.renews, clock: Fixture.clock)
        }
        #expect(line(SubscriptionNextPayment(amountCents: 1650, currency: "jpy")) == "¥1,650 on February 15, 2027")
        #expect(line(SubscriptionNextPayment(amountCents: 1999, currency: "eur")) == "€19.99 on February 15, 2027")
        #expect(line(nil) == "¥1,500 on February 15, 2027")
    }
}

extension SubscriptionPaymentDue {
    /// This payment with another's days, to compare the rest.
    fileprivate func withDays(from other: SubscriptionPaymentDue) -> SubscriptionPaymentDue {
        SubscriptionPaymentDue(
            plan: plan, amountCents: amountCents, currency: currency, declinedOn: other.declinedOn, payBy: other.payBy,
            periodEndsOn: other.periodEndsOn)
    }
}
