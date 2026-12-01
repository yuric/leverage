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
/// it, and records each call. Checkout and the portal throw `.notSetUp`
/// until a test sets their answers, so no test opens a page by accident.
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
    /// When set, Checkout and the portal wait for this stream to finish
    /// before they answer, so a test can act while a call is under way.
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
}
