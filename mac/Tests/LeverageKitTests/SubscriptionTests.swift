import Foundation
import LeverageKit
import Testing

/// The subscription's plans and its state on the owner's Mac (FR-007,
/// FR-023, ADR 0023).
@Suite("Subscription")
struct SubscriptionTests {
    static let planListJSON = """
        {"plans":[
          {"key":"pro","name":"Pro","amount_cents":10000,"currency":"usd","interval":"month",
           "includes":["Everything in Leverage"],"support":"Private email support, answered within one business day",
           "offered":true,"future_field":{"a":1}},
          {"key":"legacy","name":"Legacy","amount_cents":750,"currency":"usd","interval":"month",
           "includes":[],"support":"Email","offered":false}
        ],"unknown_top_level":true}
        """

    @Test("a plan is its key, written as a bare string, so stored and served states read as before")
    func planKey() throws {
        #expect(SubscriptionPlan(key: "plus").key == "plus")
        let data = try JSONEncoder().encode(SubscriptionPlan(key: "plus"))
        #expect(String(decoding: data, as: UTF8.self) == #""plus""#)
        #expect(try JSONDecoder().decode(SubscriptionPlan.self, from: Data(#""team""#.utf8)) == SubscriptionPlan(key: "team"))
        let old = Data(#"{"status":"active","plan":"starter","renews_on":"2027-01-15T10:30:00Z"}"#.utf8)
        let state = try JSONDecoder.subscription.decode(SubscriptionState.self, from: old)
        #expect(state.plan == SubscriptionPlan(key: "starter"))
        let again = try JSONEncoder.subscription.encode(state)
        let object = try #require(JSONSerialization.jsonObject(with: again) as? [String: Any])
        #expect(object["plan"] as? String == "starter")
    }

    @Test("the service's plan list decodes, ignoring fields it does not know, with a retired plan marked")
    func planListDecoding() throws {
        struct Answer: Decodable { let plans: [SubscriptionPlanDetails] }
        let plans = try JSONDecoder().decode(Answer.self, from: Data(Self.planListJSON.utf8)).plans
        #expect(plans == [
            SubscriptionPlanDetails(
                key: "pro", name: "Pro", amountCents: 10000, currency: "usd", interval: "month",
                includes: ["Everything in Leverage"],
                support: "Private email support, answered within one business day", offered: true),
            SubscriptionPlanDetails(
                key: "legacy", name: "Legacy", amountCents: 750, support: "Email", offered: false),
        ])
        #expect(plans.offered.map(\.key) == ["pro"])
        #expect(plans[0].plan == SubscriptionPlan(key: "pro"))
        #expect(plans.name(for: SubscriptionPlan(key: "legacy")) == "Legacy")
        #expect(plans.name(for: SubscriptionPlan(key: "team")) == "Team")
        #expect(plans.details(for: SubscriptionPlan(key: "team")) == nil)
    }

    @Test("each state is written with its status and read back as it was")
    func coding() throws {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let states: [SubscriptionState] = [
            .none, .active(plan: .plus, renewsOn: day),
            .paymentDue(SubscriptionPaymentDue(plan: .plus, amountCents: 2000, declinedOn: day, payBy: day)),
            .cancelled(plan: .pro, endsOn: day),
        ]
        let statuses = ["none", "active", "payment_due", "cancelled"]
        for (state, status) in zip(states, statuses) {
            let data = try JSONEncoder.subscription.encode(state)
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(object["status"] as? String == status)
            #expect(try JSONDecoder.subscription.decode(SubscriptionState.self, from: data) == state)
        }
    }

    @Test("the plan a state names: none for no subscription, the failed payment's plan while a payment is due")
    func plan() {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(SubscriptionState.none.plan == nil)
        #expect(SubscriptionState.active(plan: .starter, renewsOn: day).plan == .starter)
        #expect(
            SubscriptionState.paymentDue(
                SubscriptionPaymentDue(plan: .pro, amountCents: 10_000, declinedOn: day, payBy: day)
            ).plan == .pro)
        #expect(SubscriptionState.cancelled(plan: .plus, endsOn: day).plan == .plus)
    }

    @Test("a build with no subscription service has no subscription, and buys and manages nothing")
    func stub() async throws {
        let service = NoSubscriptionService()
        #expect(try await service.subscription() == .none)
        #expect(try await service.plans() == .empty)
        #expect(!service.isAvailable)
        await #expect(throws: SubscriptionServiceError.notSetUp) { _ = try await service.openCheckout(for: .plus) }
        await #expect(throws: SubscriptionServiceError.notSetUp) {
            _ = try await service.cancelCheckout(SubscriptionCheckout(
                url: URL(string: "https://checkout.stripe.com/c/pay/cs_test_plus")!, plan: .plus, attempt: "41"))
        }
        await #expect(throws: SubscriptionServiceError.notSetUp) {
            _ = try await service.checkoutStatus(of: SubscriptionCheckout(
                url: URL(string: "https://checkout.stripe.com/c/pay/cs_test_plus")!, plan: .plus, expiresAt: .now))
        }
        await #expect(throws: SubscriptionServiceError.notSetUp) { _ = try await service.openPortal(nil) }
        #expect(try await service.receipts().isEmpty)
        await #expect(throws: SubscriptionServiceError.notSetUp) { _ = try await service.changePlan(to: .pro) }
        await #expect(throws: SubscriptionServiceError.notSetUp) { _ = try await service.cancelSubscription() }
    }

    @Test("a store kept in memory starts with no subscription and keeps what it is given for its account alone")
    func inMemory() throws {
        let store = InMemorySubscriptionStore()
        let owner = UUID()
        let other = UUID()
        #expect(store.load(account: owner) == .none)
        let snapshot = SubscriptionSnapshot(
            .active(plan: .plus, renewsOn: Date(timeIntervalSince1970: 0)), paymentMethod: .init(kind: .link))
        try store.save(snapshot, account: owner)
        #expect(store.load(account: owner) == snapshot)
        #expect(store.load(account: other) == .none)
    }

    // MARK: the snapshot and its payment method (FR-016, FR-023)

    @Test("a snapshot is written flat, in the service's shape, and read back with its payment method")
    func snapshotCoding() throws {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let card = SubscriptionPaymentMethod(kind: .card, brand: "visa", last4: "4242", expMonth: 12, expYear: 2030)
        let snapshot = SubscriptionSnapshot(.active(plan: .plus, renewsOn: day), paymentMethod: card)
        let data = try JSONEncoder.subscription.encode(snapshot)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["status", "plan", "renews_on", "payment_method"])
        #expect(try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data) == snapshot)
        let bare = try JSONEncoder.subscription.encode(SubscriptionSnapshot.none)
        #expect(String(decoding: bare, as: UTF8.self) == #"{"status":"none"}"#)
    }

    @Test("a file D2 wrote, with the state alone, reads as that state with no payment method")
    func earlierFile() throws {
        let data = Data(#"{"plan":"pro","renews_on":"2027-01-15T00:00:00Z","status":"active"}"#.utf8)
        let snapshot = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data)
        #expect(snapshot.state.plan == .pro)
        #expect(snapshot.paymentMethod == nil)
    }

    @Test("each kind Stripe reports is kept by name; a payment method that cannot be read is left out")
    func kinds() throws {
        for name in ["card", "apple_pay", "link", "us_bank_account"] {
            let data = Data(#"{"status":"none","payment_method":{"kind":"\#(name)"}}"#.utf8)
            let method = try #require(try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data).paymentMethod)
            #expect(method.kind.stripeName == name)
        }
        #expect(SubscriptionPaymentMethod.Kind(stripeName: "apple_pay") == .applePay)
        #expect(SubscriptionPaymentMethod.Kind(stripeName: "sepa_debit") == .other("sepa_debit"))
        let broken = Data(#"{"status":"none","payment_method":{"brand":"visa"}}"#.utf8)
        #expect(try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: broken) == .none)
    }

    @Test("only four digits are ever kept of a card: anything longer is dropped (FR-016)")
    func lastFourOnly() throws {
        for text in ["4242424242424242", "424", "42a2", "４２４２"] {
            #expect(SubscriptionPaymentMethod(kind: .card, last4: text).last4 == nil)
            let data = Data(#"{"kind":"card","brand":"visa","last4":"\#(text)"}"#.utf8)
            #expect(try JSONDecoder.subscription.decode(SubscriptionPaymentMethod.self, from: data).last4 == nil)
        }
        #expect(SubscriptionPaymentMethod(kind: .card, last4: "0042").last4 == "0042")
    }

    // MARK: the next payment and the paid period (FR-012, FR-015)

    @Test("a next payment is written beside the state and read back; a file without one reads as none")
    func nextPaymentCoding() throws {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = SubscriptionSnapshot(
            .active(plan: .plus, renewsOn: day), paymentMethod: .init(kind: .link),
            nextPayment: SubscriptionNextPayment(amountCents: 2163, currency: "usd"))
        let data = try JSONEncoder.subscription.encode(snapshot)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["status", "plan", "renews_on", "payment_method", "next_payment"])
        let next = try #require(object["next_payment"] as? [String: Any])
        #expect(next["amount_cents"] as? Int == 2163)
        #expect(next["currency"] as? String == "usd")
        #expect(try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data) == snapshot)

        let earlier = Data(#"{"plan":"plus","renews_on":"2027-01-15T00:00:00Z","status":"active","payment_method":{"kind":"link"}}"#.utf8)
        let read = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: earlier)
        #expect(read.nextPayment == nil)
        #expect(read.paymentMethod == SubscriptionPaymentMethod(kind: .link))
        let broken = Data(#"{"status":"active","plan":"plus","renews_on":"2027-01-15T00:00:00Z","next_payment":{"amount_cents":"lots"}}"#.utf8)
        let lenient = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: broken)
        #expect(lenient.nextPayment == nil)
        #expect(lenient.state.plan == .plus)
    }

    @Test("a payment due keeps the end of the paid period when the service gives it, and reads without it")
    func periodEndsOn() throws {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let ends = Date(timeIntervalSince1970: 1_801_209_600)
        let due = SubscriptionPaymentDue(plan: .plus, amountCents: 2000, declinedOn: day, payBy: day, periodEndsOn: ends)
        let data = try JSONEncoder.subscription.encode(SubscriptionState.paymentDue(due))
        #expect(String(decoding: data, as: UTF8.self).contains(#""period_ends_on":"#))
        #expect(try JSONDecoder.subscription.decode(SubscriptionState.self, from: data) == .paymentDue(due))

        let without = SubscriptionPaymentDue(plan: .plus, amountCents: 2000, declinedOn: day, payBy: day)
        #expect(without.periodEndsOn == nil)
        let bare = try JSONEncoder.subscription.encode(without)
        #expect(!String(decoding: bare, as: UTF8.self).contains("period_ends_on"))
        let earlier = Data(#"{"status":"payment_due","payment_due":{"plan":"plus","amount_cents":2000,"declined_on":"2026-12-15T08:00:00Z","pay_by":"2026-12-29T08:00:00Z"}}"#.utf8)
        guard case .paymentDue(let read) = try JSONDecoder.subscription.decode(SubscriptionState.self, from: earlier) else {
            Issue.record("not a payment due")
            return
        }
        #expect(read.periodEndsOn == nil)
    }

    // Finding 5 of the third review of #301.
    @Test("one failed payment stays the same payment when its currency is named later or its first failure is moved earlier; another plan, amount or invoice does not")
    func samePayment() {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let window: TimeInterval = 14 * 86_400
        let kept = SubscriptionPaymentDue(plan: .plus, amountCents: 2000, declinedOn: day, payBy: day.addingTimeInterval(window))
        // v0.1.0-beta.6 kept no currency; the service names US dollars now.
        let named = SubscriptionPaymentDue(
            plan: .plus, amountCents: 2000, currency: "usd", declinedOn: day, payBy: day.addingTimeInterval(window),
            periodEndsOn: day.addingTimeInterval(30 * 86_400))
        #expect(kept.isSamePayment(as: named) && named.isSamePayment(as: kept))
        // An earlier attempt delivered late: first failure and deadline both move.
        let earlier = day.addingTimeInterval(-3 * 86_400)
        let revised = SubscriptionPaymentDue(
            plan: .plus, amountCents: 2000, currency: "usd", declinedOn: earlier, payBy: earlier.addingTimeInterval(window))
        #expect(kept.isSamePayment(as: revised) && revised.isSamePayment(as: kept))

        // Declined at the same moment: $20 of Plus and $100 of Pro.
        let pro = SubscriptionPaymentDue(plan: .pro, amountCents: 10_000, declinedOn: day, payBy: day.addingTimeInterval(window))
        #expect(!kept.isSamePayment(as: pro))
        let euros = SubscriptionPaymentDue(
            plan: .plus, amountCents: 2000, currency: "eur", declinedOn: day, payBy: day.addingTimeInterval(window))
        #expect(!kept.isSamePayment(as: euros))
        // The next invoice, declined once this one's time to pay is over.
        let next = day.addingTimeInterval(window)
        let following = SubscriptionPaymentDue(plan: .plus, amountCents: 2000, declinedOn: next, payBy: next.addingTimeInterval(window))
        #expect(!kept.isSamePayment(as: following) && !following.isSamePayment(as: kept))
    }

    // Finding 5 of the seventh review of #301.
    @Test("two payments that both name their invoice are compared by the invoice alone; one that names none keeps the earlier comparison")
    func samePaymentByInvoice() throws {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let window: TimeInterval = 14 * 86_400
        func due(_ invoice: String?, declined: Date = day, amount: Int = 2000) -> SubscriptionPaymentDue {
            SubscriptionPaymentDue(
                plan: .plus, amountCents: amount, currency: "usd", declinedOn: declined, payBy: declined.addingTimeInterval(window),
                invoiceID: invoice)
        }
        // Two invoices of the same plan and amount, declined a day apart.
        let first = due("in_made_up_1")
        let second = due("in_made_up_2", declined: day.addingTimeInterval(86_400))
        #expect(!first.isSamePayment(as: second) && !second.isSamePayment(as: first))
        #expect(!first.isSamePayment(as: due("in_made_up_2")))
        // One invoice whose first failure moved by more than its time to pay.
        let moved = due("in_made_up_1", declined: day.addingTimeInterval(-20 * 86_400))
        #expect(first.isSamePayment(as: moved) && moved.isSamePayment(as: first))
        // Kept before the service named the invoice: the earlier comparison.
        #expect(due(nil).isSamePayment(as: first) && first.isSamePayment(as: due(nil)))
        #expect(!due(nil).isSamePayment(as: moved))

        let answer = Data(#"{"status":"payment_due","payment_due":{"plan":"plus","amount_cents":2000,"currency":"usd","declined_on":"2026-12-15T08:00:00Z","pay_by":"2026-12-29T08:00:00Z","invoice_id":"in_made_up_1"}}"#.utf8)
        let read = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: answer)
        #expect(read.paymentDue?.invoiceID == "in_made_up_1")
        let written = try JSONEncoder.subscription.encode(read)
        #expect(try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: written) == read)
        #expect(!String(decoding: try JSONEncoder.subscription.encode(SubscriptionSnapshot(.paymentDue(due(nil)))), as: UTF8.self).contains("invoice_id"))
    }
}
