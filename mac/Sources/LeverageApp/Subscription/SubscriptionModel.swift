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
    /// A failed payment shown whose announcement is not settled. `isNew` is
    /// nil while nothing could say whether it is new: the store could not
    /// keep it, or could not read the account's history (`PaymentNews`).
    /// The first save that can say decides it, a note's included; `isNew`
    /// true is one decided new, which the flow that saved announces at
    /// once (`takeAnnouncement`).
    @ObservationIgnored private var undecided: (payment: SubscriptionPaymentDue, isNew: Bool?)?
    /// The announcement a note's save started, for a test to wait for.
    @ObservationIgnored private(set) var announcement: Task<Void, Never>?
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
    /// Told when an answer of the service was shown, so what the plan allows
    /// may have changed (FR-197): the plan's agents count goes to the server
    /// from here while its agent management switch is on.
    @ObservationIgnored var onEntitlementsChanged: (@MainActor () -> Void)?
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
    /// How many requests of the subscription's state were asked, and the
    /// order of the latest one whose answer was shown.
    @ObservationIgnored private var issued = 0
    @ObservationIgnored private var applied = 0
    /// The requests sent and not yet answered, by their tickets.
    @ObservationIgnored private var unanswered: Set<Int> = []
    /// The requests sent while another was still unanswered.
    @ObservationIgnored private var sentDuringAnother: Set<Int> = []
    /// The same order for the reads of the plan list.
    @ObservationIgnored private var plansAsked = 0
    @ObservationIgnored private var plansApplied = 0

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
        // The snapshot and its undecided payment come from one read: when
        // it fails the subscription is unknown and not kept, so the first
        // answer is saved, and that save asks the store again.
        let kept = account.flatMap { store.held(account: $0) }
        snapshot = kept?.snapshot ?? .none
        known = kept != nil
        persisted = kept != nil
        // A failed payment kept while its history could not be read is
        // still to be decided, by this model's saves.
        if let payment = kept?.undecided, case .paymentDue(let due) = snapshot.state,
           payment.isSamePayment(as: due) {
            undecided = (payment, nil)
        }
    }

    /// Whether an answer may still be shown, kept, or open a page: the
    /// session it was asked in is still the app's, and was not refused.
    var isCurrent: Bool { !sessionEnded && sessionIsCurrent() }

    /// Keeps `snapshot` for this model's account, and answers what was
    /// kept: with the notes already kept on the same failed payment, and
    /// what the account's history says of that payment. Nothing is kept
    /// without an account. Records whether the store took it, and settles
    /// an undecided announcement of that payment when the store can say:
    /// every save goes through here, so none loses the answer.
    private func keep(_ snapshot: SubscriptionSnapshot) throws -> SubscriptionKept {
        var kept = SubscriptionKept(snapshot: snapshot, news: .new)
        if let account {
            do {
                kept = try store.keep(snapshot, account: account)
                persisted = true
            } catch {
                persisted = false
                throw error
            }
        }
        if let waiting = undecided, waiting.isNew == nil, case .paymentDue(let due) = snapshot.state,
           waiting.payment.isSamePayment(as: due) {
            switch kept.news {
            case .new: undecided = (waiting.payment, true)
            case .known: undecided = nil
            case .unknown: break
            }
        }
        return kept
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

    /// What the plan allows, only once it is known (FR-207, proposed): nil
    /// while the subscription or the plans are unread, or when the plan is
    /// one the list lacks. Unlike `entitlements`, an unknown plan is never
    /// read as unlimited; only a build with no subscription service is.
    var knownEntitlements: PlanEntitlements? {
        guard service.isAvailable else { return .unlimited }
        guard known, planList != nil else { return nil }
        let resolved = entitlements
        return resolved.appliesLimits ? resolved : nil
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
        let read = await read()
        guard isCurrent else { return nil }
        let plansRead = await readPlans()
        guard isCurrent else { return nil }
        // A read whose answer came after a later request's was shown did
        // not fail: what that later answer said is what the plan allows.
        return read != .failed && plansRead != .failed ? entitlements : .unlimited
    }

    /// How a read of the service ended.
    private enum ReadOutcome {
        /// Its answer is shown.
        case shown
        /// It was answered, after a later request's answer was shown.
        case superseded
        /// It was not answered, or the session ended.
        case failed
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
        // A note's save can be the one that says the payment is new: it is
        // announced here, not left for a read that a quit may come before.
        if let notification = takeAnnouncement() {
            announcement = Task { [notifier] in await notifier.post(notification) }
        }
    }

    /// The announcement of a failed payment a save just decided is new,
    /// taken once: nil while it is undecided, known or already taken.
    private func takeAnnouncement() -> OwnerNotification? {
        guard let decided = undecided, decided.isNew == true else { return nil }
        undecided = nil
        return needsYouRow.map { OwnerNotification(itemID: $0.id, title: $0.heading, body: $0.body) }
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
    func refresh() async -> Bool { await read() == .shown }

    private func read() async -> ReadOutcome {
        // The read is bound to this session's bearer as it is now: one taken
        // after the session ended is never sent.
        guard isCurrent else { return .failed }
        let asked = ticket()
        defer { answered(asked) }
        let answer: SubscriptionSnapshot
        do {
            answer = try await service.bound().subscription()
        } catch SubscriptionServiceError.signedOut {
            signedOut()
            return .failed
        } catch {
            if !(error is CancellationError) { log.warning("the subscription could not be read: \(error.localizedDescription)") }
            return .failed
        }
        guard !Task.isCancelled, isCurrent else { return .failed }
        // A read answered after a later one was shown says nothing new.
        return await adopt(answer, asked: asked) ? .shown : (isCurrent ? .superseded : .failed)
    }

    /// Shows the answer of a plan change or a cancel that was sent as
    /// `asked` (`ticket()`, taken before it was sent). When it overlapped
    /// any other request, in either direction, one still unanswered when
    /// it was sent or one sent before it was answered, the order the
    /// service handled the two in is not known: either answer may be of
    /// a state before the other's. So the subscription is read again and
    /// that answer is shown instead; only when that read fails is this
    /// answer shown, and then only if no later one was.
    func adoptReply(_ answer: SubscriptionSnapshot, asked: Int) async {
        let overlapped = sentDuringAnother.contains(asked) || issued > asked
        answered(asked)
        if overlapped, await read() != .failed { return }
        await adopt(answer, asked: asked)
    }

    /// Asks the service for its plans, shows the list and keeps it on this
    /// Mac. A read that fails keeps the list the Mac had. A list answered
    /// after the session ended is neither shown nor kept, so it never writes
    /// over a newer session's. Answers whether the read worked.
    @discardableResult
    func refreshPlans() async -> Bool { await readPlans() == .shown }

    private func readPlans() async -> ReadOutcome {
        guard isCurrent else { return .failed }
        plansAsked += 1
        let asked = plansAsked
        do {
            let answer = try await service.bound().plans()
            guard !Task.isCancelled, isCurrent else { return .failed }
            // A list answered after a later read's was shown is older.
            guard asked > plansApplied else { return .superseded }
            plansApplied = asked
            if answer != planList {
                planList = answer
                do {
                    try plansStore.save(answer)
                } catch {
                    log.warning("the plans could not be kept on this Mac: \(error.localizedDescription)")
                }
            }
        } catch {
            if error is CancellationError { return .failed }
            log.warning("the plans could not be read: \(error.localizedDescription)")
            plansRead = true
            if error as? SubscriptionServiceError == .signedOut { signedOut() }
            return .failed
        }
        plansRead = true
        onEntitlementsChanged?()
        return .shown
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
    /// it is new to this model and the account's history, as the store
    /// reads it, does not hold it. While the store cannot keep it, or
    /// cannot read that history, nothing can say, and it is not announced:
    /// it stays undecided, the store is asked again with every answer, and
    /// the first save that can say decides it, a note's included. An answer
    /// that arrives after the session ended is dropped.
    ///
    /// Answers are shown in the order they were asked for, not the order
    /// they arrive in. A read is asked when it is sent (`ticket()`, passed
    /// as `asked`), so a read that arrives after a later request's answer
    /// was shown is dropped, with whatever was saved since, a note
    /// included. A plan change or a cancel takes its ticket when sent too
    /// (`adoptReply`). Without `asked` the answer is taken as asked now.
    /// Answers whether the answer was shown.
    @discardableResult
    func adopt(_ answer: SubscriptionSnapshot, asked: Int? = nil) async -> Bool {
        let order = asked ?? ticket()
        answered(order)
        guard isCurrent else { return false }
        guard order > applied else { return false }
        applied = order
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
        guard case .paymentDue(let due) = read else {
            undecided = nil
            if updated != previousSnapshot || !persisted { updated = kept(updated) }
            snapshot = updated
            onEntitlementsChanged?()
            return true
        }
        // Another payment than the one waiting: that question is over.
        if let waiting = undecided, !waiting.payment.isSamePayment(as: due) { undecided = nil }
        if Self.newFailure(due, after: previous), undecided == nil { undecided = (due, nil) }
        // The store is asked while anything it holds may differ, and while
        // it has yet to say whether this payment is new (`keep` settles it).
        let asks = undecided.map { $0.isNew == nil } ?? false
        if updated != previousSnapshot || !persisted || asks { updated = kept(updated) }
        snapshot = updated
        onEntitlementsChanged?()
        if let notification = takeAnnouncement() { await notifier.post(notification) }
        return true
    }

    /// The order of the next request of the subscription's state, taken
    /// when it is sent. Whoever takes one says when its request was
    /// answered or failed (`answered`; `adopt` and `adoptReply` do).
    func ticket() -> Int {
        issued += 1
        if !unanswered.isEmpty { sentDuringAnother.insert(issued) }
        unanswered.insert(issued)
        return issued
    }

    /// The request sent as `asked` was answered, or failed.
    func answered(_ asked: Int) {
        unanswered.remove(asked)
        sentDuringAnother.remove(asked)
    }

    /// `updated` as the store kept it, or as it is when the save failed.
    private func kept(_ updated: SubscriptionSnapshot) -> SubscriptionSnapshot {
        do {
            return try keep(updated).snapshot
        } catch {
            log.warning("the subscription could not be kept on this Mac: \(error.localizedDescription)")
            return updated
        }
    }

    /// Whether `due` is a failed payment the Mac did not know of: another
    /// one (`SubscriptionPaymentDue.isSamePayment`), or none before.
    private static func newFailure(_ due: SubscriptionPaymentDue, after previous: SubscriptionState) -> Bool {
        guard case .paymentDue(let known) = previous else { return true }
        return !known.isSamePayment(as: due)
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
