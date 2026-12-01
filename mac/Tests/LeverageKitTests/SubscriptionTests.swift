import Foundation
import LeverageKit
import Testing

/// The subscription's plans and its state on the owner's Mac (FR-007,
/// FR-023, ADR 0023).
@Suite("Subscription")
struct SubscriptionTests {
    @Test("the three plans are Starter at $7, Plus at $20 and Pro at $100 a month, keyed as the service keys them")
    func plans() {
        #expect(SubscriptionPlan.allCases.map(\.rawValue) == ["starter", "plus", "pro"])
        #expect(SubscriptionPlan.allCases.map(\.name) == ["Starter", "Plus", "Pro"])
        #expect(SubscriptionPlan.allCases.map(\.monthlyDollars) == [7, 20, 100])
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
        await #expect(throws: SubscriptionServiceError.notSetUp) { _ = try await service.openCheckout(for: .plus) }
        await #expect(throws: SubscriptionServiceError.notSetUp) { try await service.cancelCheckout() }
        await #expect(throws: SubscriptionServiceError.notSetUp) { _ = try await service.openPortal(nil) }
    }

    @Test("a store kept in memory starts with no subscription and keeps what it is given")
    func inMemory() throws {
        let store = InMemorySubscriptionStore()
        #expect(store.load() == .none)
        let snapshot = SubscriptionSnapshot(
            .active(plan: .plus, renewsOn: Date(timeIntervalSince1970: 0)), paymentMethod: .init(kind: .link))
        try store.save(snapshot)
        #expect(store.load() == snapshot)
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
}
