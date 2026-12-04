import Foundation
import LeverageKit

extension SubscriptionPlan {
    /// The keys of the plans the service seeds, for tests. The app itself
    /// names no plan: what they are called and cost comes from `FakeSubscriptionService.samplePlans`.
    public static let starter = SubscriptionPlan(key: "starter")
    public static let plus = SubscriptionPlan(key: "plus")
    public static let pro = SubscriptionPlan(key: "pro")
}

/// A `SubscriptionPlansStoring` in memory, for tests.
public final class FakeSubscriptionPlansStore: SubscriptionPlansStoring, @unchecked Sendable {
    public let stored: Locked<SubscriptionPlanList?>
    /// Every list `save` was given, in order.
    public let saves = Locked<[SubscriptionPlanList]>([])

    public init(list: SubscriptionPlanList? = nil) {
        self.stored = Locked(list)
    }

    /// A store holding a list of these plans alone, with no features.
    public convenience init(stored plans: [SubscriptionPlanDetails]?) {
        self.init(list: plans.map { SubscriptionPlanList(plans: $0) })
    }

    public func load() -> SubscriptionPlanList? { stored.value }

    public func save(_ plans: SubscriptionPlanList) throws {
        saves.update { $0.append(plans) }
        stored.value = plans
    }
}

/// A `SubscriptionStoring` in memory, for tests. A test can start it at a
/// state, make saving fail, and read what was saved, in order. `stored` is
/// what is kept for `account`, the made-up hosted account the tests sign in
/// with; every other account's is in `others`.
public final class FakeSubscriptionStore: SubscriptionStoring, @unchecked Sendable {
    /// The hosted account `stored` belongs to.
    public static let account = UUID(uuidString: "5B9144B7-3C5F-4425-90E9-11BF3C65521A")!

    public let stored: Locked<SubscriptionSnapshot>
    /// What is kept for accounts other than `account`.
    public let others = Locked<[UUID: SubscriptionSnapshot]>([:])
    /// Every snapshot `save` was given, for any account, in order, failures included.
    public let saves = Locked<[SubscriptionSnapshot]>([])
    /// The account of each of `saves`, in the same order.
    public let savedAccounts = Locked<[UUID]>([])
    /// When set, `save` throws it and keeps nothing.
    public let failure = Locked<(any Error)?>(nil)

    public init(stored: SubscriptionSnapshot = .none) {
        self.stored = Locked(stored)
    }

    public convenience init(stored state: SubscriptionState) {
        self.init(stored: SubscriptionSnapshot(state))
    }

    /// Whether the service was ever heard from for `account`: when false,
    /// nothing is kept for it and its subscription is unknown.
    public let heard = Locked(true)
    /// How many of the next reads of what is kept fail, as a file that
    /// cannot be read for a moment does: they answer unknown, and what is
    /// kept stays.
    public let failKeptReads = Locked(0)

    public func kept(account: UUID) -> SubscriptionSnapshot? {
        let fails = failKeptReads.update { count -> Bool in
            guard count > 0 else { return false }
            count -= 1
            return true
        }
        return fails ? nil : stored(for: account)
    }

    private func stored(for account: UUID) -> SubscriptionSnapshot? {
        account == Self.account ? (heard.value ? stored.value : nil) : others.value[account]
    }

    /// When true, the history before what is kept here cannot be read, as
    /// an earlier build's file that cannot be: a failed payment not kept
    /// here is neither known nor new.
    public let historyUnreadable = Locked(false)
    /// Whether that history, once read, holds the undecided payment.
    public let historyHoldsIt = Locked(false)
    /// The failed payment kept while the history could not be read.
    public let undecided = Locked<SubscriptionPaymentDue?>(nil)
    /// Each account's failed payments held before the one kept now.
    public let earlier = Locked<[UUID: [SubscriptionEarlierPayment]]>([:])

    public func undecidedPayment(account: UUID) -> SubscriptionPaymentDue? {
        account == Self.account ? undecided.value : nil
    }

    /// Keeps `snapshot` with the notes kept on the same failed payment, as
    /// the store on disk does, and decides its news as that store does.
    public func keep(_ snapshot: SubscriptionSnapshot, account: UUID) throws -> SubscriptionKept {
        saves.update { $0.append(snapshot) }
        savedAccounts.update { $0.append(account) }
        if let error = failure.value { throw error }
        let question = account == Self.account ? undecided.value : nil
        var kept = earlier.update {
            SubscriptionKept.keeping(snapshot, over: stored(for: account), earlier: &$0[account, default: []], question: question)
        }
        if account == Self.account {
            if case .paymentDue(let due) = snapshot.state {
                if kept.news == .new || undecided.value == due || kept.undecided {
                    let news: PaymentNews = historyUnreadable.value ? .unknown : (historyHoldsIt.value ? .known : .new)
                    undecided.value = news == .unknown ? due : nil
                    kept = SubscriptionKept(snapshot: kept.snapshot, news: news)
                }
            } else {
                undecided.value = nil
            }
        }
        if account == Self.account {
            stored.value = kept.snapshot
            heard.value = true
        } else {
            others.update { $0[account] = kept.snapshot }
        }
        return kept
    }
}

/// A `SubscriptionServiceClient` that answers what the test sets, or throws
/// it, and records each call. Checkout, the portal, a plan change and a
/// cancel throw `.notSetUp` until a test sets their answers, so no test
/// opens a page or changes the subscription by accident.
public final class FakeSubscriptionService: SubscriptionServiceClient, @unchecked Sendable {
    public let answer = Locked<Result<SubscriptionSnapshot, any Error>>(.success(.none))
    /// The plans the service seeds, in its order: Pro, Starter, Plus.
    public static let samplePlans: [SubscriptionPlanDetails] = [
        SubscriptionPlanDetails(
            key: "pro", name: "Pro", amountCents: 10000, includes: ["Everything in Leverage"],
            support: "Private email support, answered within one business day"),
        SubscriptionPlanDetails(
            key: "starter", name: "Starter", amountCents: 700, includes: ["Everything in Leverage"],
            support: "Community support through GitHub"),
        SubscriptionPlanDetails(
            key: "plus", name: "Plus", amountCents: 2000, includes: ["Everything in Leverage"],
            support: "Private email support, answered within three business days"),
    ]
    /// What `plans` answers; the sample plans, with no features, until a test sets another.
    public let plansAnswer = Locked<Result<SubscriptionPlanList, any Error>>(
        .success(SubscriptionPlanList(plans: FakeSubscriptionService.samplePlans)))
    /// What `isAvailable` answers.
    public let available = Locked(true)
    public let planReads = Locked(0)
    /// When set, `plans` takes its answer, then waits for this stream to
    /// finish before it gives it.
    public let plansGate = Locked<AsyncStream<Void>?>(nil)
    public let reads = Locked(0)
    /// When set, `subscription` waits for this stream to finish before it answers.
    public let readGate = Locked<AsyncStream<Void>?>(nil)
    /// What `openCheckout` answers, given the plan.
    public let checkoutAnswer = Locked<@Sendable (SubscriptionPlan) throws -> SubscriptionCheckout>({ _ in
        throw SubscriptionServiceError.notSetUp
    })
    /// The plans Checkout was opened for, in order.
    public let checkouts = Locked<[SubscriptionPlan]>([])
    /// What `cancelCheckout` throws, if anything.
    public let cancelFailure = Locked<(any Error)?>(nil)
    public let cancels = Locked(0)
    /// The Checkouts each cancel named, in order.
    public let cancelled = Locked<[SubscriptionCheckout]>([])
    /// What a cancel that does not throw answers.
    public let cancelAnswer = Locked<SubscriptionCheckoutStatus>(.expired)
    /// When set, `cancelCheckout` waits for this stream to finish before it answers.
    public let cancelGate = Locked<AsyncStream<Void>?>(nil)
    /// What `checkoutStatus` answers, given the Checkout; open until a test
    /// says otherwise.
    public let checkoutStatusAnswer = Locked<@Sendable (SubscriptionCheckout) throws -> SubscriptionCheckoutStatus?>({ _ in
        .open
    })
    /// The Checkouts whose status was asked, in order.
    public let checkoutStatusReads = Locked<[SubscriptionCheckout]>([])
    /// When set, `checkoutStatus` waits for this stream to finish before it answers.
    public let checkoutStatusGate = Locked<AsyncStream<Void>?>(nil)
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
    /// When set, Checkout, the portal, a confirmed review, a plan change
    /// and a cancel wait for this stream to finish before they answer.
    public let gate = Locked<AsyncStream<Void>?>(nil)

    public init() {}

    public var isAvailable: Bool { available.value }

    /// Answers the plan list with these plans and no features.
    public func answerPlans(_ plans: [SubscriptionPlanDetails]) {
        plansAnswer.value = .success(SubscriptionPlanList(plans: plans))
    }

    /// Answers every read with `state`.
    public func answer(_ state: SubscriptionState, paymentMethod: SubscriptionPaymentMethod? = nil) {
        answer.value = .success(SubscriptionSnapshot(state, paymentMethod: paymentMethod))
    }

    public func subscription() async throws -> SubscriptionSnapshot {
        reads.update { $0 += 1 }
        if let gate = readGate.value { for await _ in gate {} }
        return try answer.value.get()
    }

    public func plans() async throws -> SubscriptionPlanList {
        planReads.update { $0 += 1 }
        let answer = plansAnswer.value
        if let gate = plansGate.value { for await _ in gate {} }
        return try answer.get()
    }

    public func openCheckout(for plan: SubscriptionPlan) async throws -> SubscriptionCheckout {
        checkouts.update { $0.append(plan) }
        if let gate = gate.value { for await _ in gate {} }
        return try checkoutAnswer.value(plan)
    }

    public func cancelCheckout(_ checkout: SubscriptionCheckout) async throws -> SubscriptionCheckoutStatus {
        cancels.update { $0 += 1 }
        cancelled.update { $0.append(checkout) }
        if let gate = cancelGate.value { for await _ in gate {} }
        if let error = cancelFailure.value { throw error }
        return cancelAnswer.value
    }

    public func checkoutStatus(of checkout: SubscriptionCheckout) async throws -> SubscriptionCheckoutStatus? {
        checkoutStatusReads.update { $0.append(checkout) }
        if let gate = checkoutStatusGate.value { for await _ in gate {} }
        return try checkoutStatusAnswer.value(checkout)
    }

    public func openPortal(_ flow: SubscriptionPortalFlow?) async throws -> URL {
        portals.update { $0.append(flow) }
        if let gate = gate.value { for await _ in gate {} }
        return try portalAnswer.value(flow)
    }

    public let settlements = Locked<[SubscriptionSettlement]>([])
    public func billingHistory() async throws -> SubscriptionBillingHistory {
        try await SubscriptionBillingHistory(receipts: receipts(), settlements: settlements.value)
    }

    public func receipts() async throws -> [SubscriptionReceipt] {
        receiptReads.update { $0 += 1 }
        if let gate = receiptsGate.value { for await _ in gate {} }
        return try receiptsAnswer.value.get()
    }

    public let reviewAnswer = Locked<@Sendable (SubscriptionChangeOperation, SubscriptionPlan?) throws -> SubscriptionChangeReview> { _, _ in
        throw SubscriptionServiceError.notSetUp
    }
    public let confirmAnswer = Locked<@Sendable (String) throws -> SubscriptionSnapshot> { _ in throw SubscriptionServiceError.notSetUp }
    public let confirmations = Locked<[String]>([])

    public func review(_ operation: SubscriptionChangeOperation, plan: SubscriptionPlan?) async throws -> SubscriptionChangeReview {
        try reviewAnswer.value(operation, plan)
    }

    public func confirm(_ token: String) async throws -> SubscriptionSnapshot {
        confirmations.update { $0.append(token) }
        if let gate = gate.value { for await _ in gate {} }
        return try confirmAnswer.value(token)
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
