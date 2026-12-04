import AppKit
import Foundation
import LeverageKit
import Observation

/// The time, calendar and locale the subscription's words are written
/// against, so a test can fix them.
struct SubscriptionClock: Sendable {
    var now: @Sendable () -> Date
    var calendar: Calendar
    var locale: Locale

    static let system = SubscriptionClock(now: { Date() }, calendar: .current, locale: .current)
}

/// The account row's second line (FR-001): a problem is drawn in the stop colour.
struct SubscriptionLine: Equatable, Sendable {
    let text: String
    let isProblem: Bool
}

/// Leverage's own subscription as this Mac knows it (FR-023): the state kept
/// in the support folder, outside the event log, and read again from the
/// subscription service. It gives the account row its second line, the
/// menu its plan, and Needs you its Subscription item (FR-017 to FR-019).
///
/// The app opens and closes that item itself, from this state: the server
/// never stores it and no event names it, so the log carries no
/// subscription state (FR-023; `opened_by: app` in `needs_you.json`). The
/// macOS notification of every Needs you item is posted once for each
/// failed payment the Mac learns of, also when it learns of it at launch.
@MainActor
@Observable
final class SubscriptionModel {
    /// The Subscription item's id, on the Needs you screen and in its notification.
    static let itemID = UUID(uuidString: "5B5C61B0-0000-4000-8000-000000000018")!

    /// The state, the payment method summary of FR-016 and the next
    /// payment, as last read.
    private(set) var snapshot: SubscriptionSnapshot
    /// Whether this Mac has heard from the subscription service for this
    /// account: a snapshot kept on this Mac, or an answer. Until it has, the
    /// subscription is unknown, and no plan feature is applied (FR-192).
    private(set) var known: Bool
    /// Whether what is shown is also kept on this Mac: a snapshot read from
    /// the store, or one the store took. A save that failed leaves it
    /// false, so the next answer is saved again even when it changes
    /// nothing, and the next launch knows the subscription.
    @ObservationIgnored private var persisted: Bool
    /// The day of a failed payment shown but not yet announced because the
    /// store could not keep it, so could not say whether it held it before:
    /// whether it is new is decided when the store next keeps it.
    @ObservationIgnored private var undecided: Date?
    /// How many answers of the service this model has taken, so the page
    /// reads the receipts again after each, also one that changed nothing.
    private(set) var answers = 0
    /// The plan list as the service last answered it, with the features and
    /// No subscription's settings (FR-191); the list kept on this Mac until a
    /// read succeeds, and nil while none was ever read.
    private(set) var planList: SubscriptionPlanList?
    /// The plans as the service last listed them, retired ones included, in
    /// its order.
    var plans: [SubscriptionPlanDetails] { planList?.plans ?? [] }
    /// A read of the plans has finished, whether or not it worked.
    private(set) var plansRead = false
    var offeredPlans: [SubscriptionPlanDetails] { plans.offered }
    var state: SubscriptionState { snapshot.state }
    var paymentMethod: SubscriptionPaymentMethod? { snapshot.paymentMethod }

    @ObservationIgnored private let store: any SubscriptionStoring
    @ObservationIgnored private let plansStore: any SubscriptionPlansStoring
    @ObservationIgnored private let service: any SubscriptionServiceClient
    @ObservationIgnored private let notifier: any Notifying
    @ObservationIgnored let clock: SubscriptionClock
    @ObservationIgnored private let log = Log(component: "subscription")
    @ObservationIgnored private let onSignedOut: @MainActor () -> Void
    /// The hosted account this model reads and keeps the subscription of;
    /// nil in a build with no hosted session, which keeps nothing.
    @ObservationIgnored let account: UUID?
    @ObservationIgnored private let sessionIsCurrent: @MainActor () -> Bool
    /// The service refused this model's session: nothing it reads or is
    /// answered from now on is shown or kept.
    @ObservationIgnored private(set) var sessionEnded = false

    /// `account` is the signed-in hosted account: only what is kept for it
    /// is shown. `sessionIsCurrent` says whether the session this model was
    /// made for is still the app's; an answer that arrives after it ended is
    /// dropped. `onSignedOut` is told when the service refuses the session.
    init(
        store: any SubscriptionStoring, plansStore: any SubscriptionPlansStoring = InMemorySubscriptionPlansStore(),
        service: any SubscriptionServiceClient, notifier: any Notifying, clock: SubscriptionClock = .system,
        account: UUID?, sessionIsCurrent: @escaping @MainActor () -> Bool = { true },
        onSignedOut: @escaping @MainActor () -> Void = {}
    ) {
        self.store = store
        self.plansStore = plansStore
        planList = plansStore.load()
        self.service = service
        self.notifier = notifier
        self.clock = clock
        self.account = account
        self.sessionIsCurrent = sessionIsCurrent
        self.onSignedOut = onSignedOut
        let kept = account.flatMap { store.kept(account: $0) }
        snapshot = kept ?? .none
        known = kept != nil
        persisted = kept != nil
    }

    /// Whether an answer may still be shown, kept, or open a page: the
    /// session it was asked in is still the app's, and was not refused.
    var isCurrent: Bool { !sessionEnded && sessionIsCurrent() }

    /// Keeps `snapshot` for this model's account, and answers what was
    /// kept: with the notes already kept on the same failed payment, and
    /// whether that payment was kept before. Nothing is kept without an
    /// account. Records whether the store took it.
    private func keep(_ snapshot: SubscriptionSnapshot) throws -> SubscriptionKept {
        guard let account else { return SubscriptionKept(snapshot: snapshot, heldPayment: false) }
        do {
            let kept = try store.keep(snapshot, account: account)
            persisted = true
            return kept
        } catch {
            persisted = false
            throw error
        }
    }

    /// The plan the owner has now, if any.
    var currentPlan: SubscriptionPlan? { Self.currentPlan(of: state, clock: clock) }

    // MARK: plan features

    /// What the owner's plan lets the app do now (FR-192). It changes as soon
    /// as a read changes the subscription or the plan list (FR-197), so the
    /// screens that show it lock and unlock without a restart. A
    /// subscription this Mac has not yet heard of from the service limits
    /// nothing: it is unknown, not No subscription (question 58 in
    /// docs/IMPLEMENTATION.md).
    var entitlements: PlanEntitlements {
        guard known else { return .unlimited }
        return PlanEntitlements.resolve(
            state: state, now: clock.now(), plans: planList, serviceAvailable: service.isAvailable)
    }

    /// The feature's name: the service's when it listed it, the app's own otherwise.
    func featureName(_ feature: PlanFeature) -> String {
        planList?.name(of: feature) ?? SubscriptionCopy.featureName(feature)
    }

    /// Reads the subscription and the plans again, then answers what the
    /// plan allows: what Connect and Add token check a count against (FR-193).
    /// When either read fails nothing is limited, so an owner whose
    /// subscription could not be read is never held to No subscription.
    /// Nil when the session ended during the check, the service's refusal
    /// included, even before the app has revoked it: the action that asked
    /// must stop and send nothing.
    func entitlementsForCount() async -> PlanEntitlements? {
        guard isCurrent else { return nil }
        let read = await refresh()
        guard isCurrent else { return nil }
        let plansRead = await refreshPlans()
        guard isCurrent else { return nil }
        return read && plansRead ? entitlements : .unlimited
    }

    // MARK: what the window shows

    var rowLine: SubscriptionLine { Self.rowLine(for: state, plans: plans, clock: clock) }
    var menuLine: String { Self.menuLine(for: state, plans: plans, clock: clock) }
    var paymentDue: SubscriptionPaymentDue? {
        if case .paymentDue(let due) = state { return due }
        return nil
    }

    var needsYouRow: NeedsYouRow? {
        var row = Self.needsYouRow(for: state, plans: plans, clock: clock)
        row?.localNotes = snapshot.localNotes
        return row
    }

    func saveNote(for payment: SubscriptionPaymentDue, previousCount: Int, text: String) throws {
        guard payment == paymentDue, previousCount == snapshot.localNotes.count else {
            throw LeverageClientError.refused(Refusal(code: .invalidState, ruleID: nil, reason: nil))
        }
        var updated = snapshot
        updated.localNotes.append(InboxNote(id: UUID(), inboxItemID: Self.itemID, text: text, createdAt: clock.now()))
        snapshot = try keep(updated).snapshot
    }
    var needsYouRows: [NeedsYouRow] { needsYouRow.map { [$0] } ?? [] }

    /// The plan the owner has now: none once a cancelled subscription has ended.
    nonisolated static func currentPlan(of state: SubscriptionState, clock: SubscriptionClock) -> SubscriptionPlan? {
        if case .cancelled(_, let endsOn) = state, endsOn <= clock.now() { return nil }
        return state.plan
    }

    static func rowLine(
        for state: SubscriptionState, plans: [SubscriptionPlanDetails], clock: SubscriptionClock
    ) -> SubscriptionLine {
        if case .paymentDue = state { return SubscriptionLine(text: SubscriptionCopy.cardDeclined.text, isProblem: true) }
        let text = currentPlan(of: state, clock: clock).map { plans.name(for: $0) } ?? SubscriptionCopy.noSubscription.text
        return SubscriptionLine(text: text, isProblem: false)
    }

    static func menuLine(
        for state: SubscriptionState, plans: [SubscriptionPlanDetails], clock: SubscriptionClock
    ) -> String {
        currentPlan(of: state, clock: clock).map { SubscriptionCopy.planWithPrice($0, plans: plans, clock: clock) }
            ?? SubscriptionCopy.noSubscription.text
    }

    static func needsYouRow(
        for state: SubscriptionState, plans: [SubscriptionPlanDetails], clock: SubscriptionClock
    ) -> NeedsYouRow? {
        guard case .paymentDue(let due) = state else { return nil }
        var row = NeedsYouRow(
            id: itemID, kind: .subscriptionPaymentFailed, taskID: nil, credentialID: nil,
            heading: SubscriptionCopy.paymentFailedHeading.text,
            body: SubscriptionCopy.paymentFailedBody(due, plans: plans, clock: clock),
            buttons: [
                NeedsYouButton(action: .updatePaymentMethod, label: SubscriptionCopy.updatePaymentMethod.text),
                NeedsYouButton(action: .openSubscription, label: SubscriptionCopy.openSubscription.text),
            ])
        row.localPayment = due
        row.chip = SubscriptionCopy.chip.text
        return row
    }

    // MARK: reading

    /// Asks the service for the subscription, shows the answer and keeps it on
    /// this Mac. A read that fails keeps the state the Mac had, except one the
    /// service refuses as signed out (`signedOut()`). An answer that arrives
    /// after the session ended is dropped. Answers whether the read worked.
    @discardableResult
    func refresh() async -> Bool {
        // The read is bound to this session's bearer as it is now: one taken
        // after the session ended is never sent.
        guard isCurrent else { return false }
        let answer: SubscriptionSnapshot
        do {
            answer = try await service.bound().subscription()
        } catch SubscriptionServiceError.signedOut {
            signedOut()
            return false
        } catch {
            if !(error is CancellationError) { log.warning("the subscription could not be read: \(error.localizedDescription)") }
            return false
        }
        guard !Task.isCancelled, isCurrent else { return false }
        await adopt(answer)
        return true
    }

    /// Asks the service for its plans, shows the list and keeps it on this
    /// Mac. A read that fails keeps the list the Mac had. A list answered
    /// after the session ended is neither shown nor kept, so it never writes
    /// over a newer session's. Answers whether the read worked.
    @discardableResult
    func refreshPlans() async -> Bool {
        guard isCurrent else { return false }
        do {
            let answer = try await service.bound().plans()
            guard !Task.isCancelled, isCurrent else { return false }
            if answer != planList {
                planList = answer
                do {
                    try plansStore.save(answer)
                } catch {
                    log.warning("the plans could not be kept on this Mac: \(error.localizedDescription)")
                }
            }
        } catch {
            if error is CancellationError { return false }
            log.warning("the plans could not be read: \(error.localizedDescription)")
            plansRead = true
            if error as? SubscriptionServiceError == .signedOut { signedOut() }
            return false
        }
        plansRead = true
        return true
    }

    /// The service refused the hosted session (its 401), or this Mac has
    /// none: the subscription is no longer shown, and nothing this model is
    /// answered afterwards is shown or kept. What is kept on this Mac stays,
    /// for its account alone, with the owner's payment notes, for when that
    /// account signs in again. The app is told once, so it ends the session
    /// as when the account service refuses it. A refusal that arrives after
    /// the session already ended changes nothing. The plan list, which needs
    /// no sign-in, is kept.
    func signedOut() {
        guard isCurrent else { return }
        sessionEnded = true
        snapshot = .none
        onSignedOut()
    }

    /// Shows a subscription the service answered with, from a read, a plan
    /// change or a cancel, and keeps it on this Mac for its account: the
    /// first answer always, as it makes the subscription known, any later
    /// one that changes it, and any answer while what is shown is not kept,
    /// as after a save that failed. Keeping it gives back the owner's notes
    /// already kept on the same failed payment, also ones this model could
    /// not read when it was made. A failed payment is announced once: when
    /// it is new to this model and the store did not already hold it; while
    /// the store cannot keep it, so cannot say, it is not announced. An
    /// answer that arrives after the session ended is dropped.
    func adopt(_ answer: SubscriptionSnapshot) async {
        guard isCurrent else { return }
        answers += 1
        known = true
        let previousSnapshot = snapshot
        let previous = previousSnapshot.state
        let read = answer.state
        var updated = answer
        updated.localNotes = []
        if case .paymentDue(let due) = read, !Self.newFailure(due, after: previous) {
            updated.localNotes = previousSnapshot.localNotes
        }
        // Whether the store held the payment: nil when it was not asked, or
        // could not answer because the save failed.
        var heldPayment: Bool?
        if updated != previousSnapshot || !persisted {
            do {
                let kept = try keep(updated)
                updated = kept.snapshot
                heldPayment = kept.heldPayment
            } catch {
                log.warning("the subscription could not be kept on this Mac: \(error.localizedDescription)")
            }
        }
        snapshot = updated
        guard case .paymentDue(let due) = read else {
            undecided = nil
            return
        }
        let candidate = Self.newFailure(due, after: previous) || undecided == due.declinedOn
        undecided = nil
        guard candidate else { return }
        guard let heldPayment else {
            // Unknown whether the store held it: announced, or not, once it can say.
            undecided = due.declinedOn
            return
        }
        if !heldPayment, let row = needsYouRow {
            await notifier.post(OwnerNotification(itemID: row.id, title: row.heading, body: row.body))
        }
    }

    /// Whether `due` is a failure the Mac did not know of: another day, or
    /// none before.
    private static func newFailure(_ due: SubscriptionPaymentDue, after previous: SubscriptionState) -> Bool {
        guard case .paymentDue(let known) = previous else { return true }
        return known.declinedOn != due.declinedOn
    }

    /// How often the subscription and the plans are read while the app runs (FR-197).
    static let readInterval: Duration = .seconds(300)

    /// Reads the subscription and the plans now, each time the app comes to
    /// the front, and every `interval` while it runs, until the task is
    /// cancelled (FR-197). The shell runs it while the owner is signed in.
    func watch(activationCenter: NotificationCenter = .default, every interval: Duration = readInterval) async {
        let (activations, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = activationCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { _ in signal.yield() }
        let timer = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                signal.yield()
            }
        }
        defer {
            timer.cancel()
            activationCenter.removeObserver(observer)
            signal.finish()
        }
        await refresh()
        await refreshPlans()
        for await _ in activations {
            if Task.isCancelled { return }
            await refresh()
            await refreshPlans()
        }
    }
}
