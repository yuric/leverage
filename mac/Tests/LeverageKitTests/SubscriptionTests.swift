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

    @Test("until the subscription service exists, the app's client reports no subscription")
    func stub() async throws {
        #expect(try await NoSubscriptionService().subscription() == .none)
    }

    @Test("a store kept in memory starts with no subscription and keeps what it is given")
    func inMemory() throws {
        let store = InMemorySubscriptionStore()
        #expect(store.load() == .none)
        let state = SubscriptionState.active(plan: .plus, renewsOn: Date(timeIntervalSince1970: 0))
        try store.save(state)
        #expect(store.load() == state)
    }
}
