import Foundation
import LeverageKit

/// A `SubscriptionStoring` in memory, for tests. A test can start it at a
/// state, make saving fail, and read what was saved, in order.
public final class FakeSubscriptionStore: SubscriptionStoring, @unchecked Sendable {
    public let stored: Locked<SubscriptionSnapshot>
    /// Every snapshot `save` was given, in order, failures included.
    public let saves = Locked<[SubscriptionSnapshot]>([])
    /// When set, `save` throws it and keeps nothing.
    public let failure = Locked<(any Error)?>(nil)

    public init(stored: SubscriptionSnapshot = .none) {
        self.stored = Locked(stored)
    }

    public convenience init(stored state: SubscriptionState) {
        self.init(stored: SubscriptionSnapshot(state))
    }

    public func load() -> SubscriptionSnapshot { stored.value }

    public func save(_ snapshot: SubscriptionSnapshot) throws {
        saves.update { $0.append(snapshot) }
        if let error = failure.value { throw error }
        stored.value = snapshot
    }
}

/// A `SubscriptionServiceClient` that answers what the test sets, or throws
/// it, and records each call. Checkout, the portal, a plan change and a
/// cancel throw `.notSetUp` until a test sets their answers, so no test
/// opens a page or changes the subscription by accident.
public final class FakeSubscriptionService: SubscriptionServiceClient, @unchecked Sendable {
    public let answer = Locked<Result<SubscriptionSnapshot, any Error>>(.success(.none))
    public let reads = Locked(0)
    /// What `openCheckout` answers, given the plan.
    public let checkoutAnswer = Locked<@Sendable (SubscriptionPlan) throws -> SubscriptionCheckout>({ _ in
        throw SubscriptionServiceError.notSetUp
    })
    /// The plans Checkout was opened for, in order.
    public let checkouts = Locked<[SubscriptionPlan]>([])
    /// What `cancelCheckout` throws, if anything.
    public let cancelFailure = Locked<(any Error)?>(nil)
    public let cancels = Locked(0)
    /// What `openPortal` answers, given the flow.
    public let portalAnswer = Locked<@Sendable (SubscriptionPortalFlow?) throws -> URL>({ _ in
        throw SubscriptionServiceError.notSetUp
    })
    /// The flows the portal was opened at, in order; nil is its front page.
    public let portals = Locked<[SubscriptionPortalFlow?]>([])
    /// What `receipts` answers; none until a test sets some.
    public let receiptsAnswer = Locked<Result<[SubscriptionReceipt], any Error>>(.success([]))
    public let receiptReads = Locked(0)
    /// When set, `receipts` waits for this stream to finish before it answers.
    public let receiptsGate = Locked<AsyncStream<Void>?>(nil)
    /// What `changePlan` answers, given the plan.
    public let planChangeAnswer = Locked<@Sendable (SubscriptionPlan) throws -> SubscriptionSnapshot>({ _ in
        throw SubscriptionServiceError.notSetUp
    })
    /// The plans the subscription was changed to, in order.
    public let planChanges = Locked<[SubscriptionPlan]>([])
    /// What `cancelSubscription` answers.
    public let cancelSubscriptionAnswer = Locked<@Sendable () throws -> SubscriptionSnapshot>({
        throw SubscriptionServiceError.notSetUp
    })
    /// How many times the subscription was cancelled.
    public let subscriptionCancels = Locked(0)
    /// When set, Checkout, the portal, a plan change and a cancel wait for
    /// this stream to finish before they answer, so a test can act while a
    /// call is under way.
    public let gate = Locked<AsyncStream<Void>?>(nil)

    public init() {}

    /// Answers every read with `state`.
    public func answer(_ state: SubscriptionState, paymentMethod: SubscriptionPaymentMethod? = nil) {
        answer.value = .success(SubscriptionSnapshot(state, paymentMethod: paymentMethod))
    }

    public func subscription() async throws -> SubscriptionSnapshot {
        reads.update { $0 += 1 }
        return try answer.value.get()
    }

    public func openCheckout(for plan: SubscriptionPlan) async throws -> SubscriptionCheckout {
        checkouts.update { $0.append(plan) }
        if let gate = gate.value { for await _ in gate {} }
        return try checkoutAnswer.value(plan)
    }

    public func cancelCheckout() async throws {
        cancels.update { $0 += 1 }
        if let error = cancelFailure.value { throw error }
    }

    public func openPortal(_ flow: SubscriptionPortalFlow?) async throws -> URL {
        portals.update { $0.append(flow) }
        if let gate = gate.value { for await _ in gate {} }
        return try portalAnswer.value(flow)
    }

    public func receipts() async throws -> [SubscriptionReceipt] {
        receiptReads.update { $0 += 1 }
        if let gate = receiptsGate.value { for await _ in gate {} }
        return try receiptsAnswer.value.get()
    }

    public func changePlan(to plan: SubscriptionPlan) async throws -> SubscriptionSnapshot {
        planChanges.update { $0.append(plan) }
        if let gate = gate.value { for await _ in gate {} }
        return try planChangeAnswer.value(plan)
    }

    public func cancelSubscription() async throws -> SubscriptionSnapshot {
        subscriptionCancels.update { $0 += 1 }
        if let gate = gate.value { for await _ in gate {} }
        return try cancelSubscriptionAnswer.value()
    }
}
