import Foundation
import LeverageKit
import Observation

/// What the Subscription page shows for the subscription this Mac knows of:
/// the plans to choose from (FR-007), or the subscription (FR-012, FR-017).
enum SubscriptionPageContent: Equatable {
    case choose
    case subscription(SubscriptionDetails)

    static func make(
        _ snapshot: SubscriptionSnapshot, plans: [SubscriptionPlanDetails], clock: SubscriptionClock
    ) -> SubscriptionPageContent {
        let state = snapshot.state
        guard let plan = SubscriptionModel.currentPlan(of: state, clock: clock) else { return .choose }
        let method = snapshot.paymentMethod
        let includes = SubscriptionCopy.includesLine(plan, plans: plans).map {
            [SubscriptionDetails.Row(label: .includes, value: $0)]
        } ?? []
        let management = snapshot.management
        let planLine = management.flatMap { value -> String? in
            guard let amount = value.amountCents, let currency = value.currency,
                  let interval = value.interval, let count = value.intervalCount else { return nil }
            return "\(plans.name(for: plan)), " + SubscriptionCopy.recurring(amount, currency, interval, count, clock: clock)
        } ?? SubscriptionCopy.planWithPrice(plan, plans: plans, clock: clock)
        switch state {
        case .none:
            return .choose
        case .active(_, let renewsOn):
            return .subscription(SubscriptionDetails(
                plan: plan, planLine: planLine, chip: .activeChip, chipTone: .done,
                rows: [
                    .init(label: .nextPayment, value: SubscriptionCopy.nextPaymentLine(
                        plan, plans: plans, payment: snapshot.nextPayment, on: renewsOn, clock: clock)),
                ] + includes,
                banner: nil, methodTitle: SubscriptionCopy.methodTitle(method),
                methodDetail: SubscriptionCopy.methodDetail(method), methodDetailIsProblem: false,
                updateIsPrimary: false, canChangePlan: management?.grantFundedPlan == nil, canCancel: true, endsOn: renewsOn,
                cancelNote: SubscriptionCopy.cancelNote(endsOn: renewsOn, clock: clock)))
        case .paymentDue(let due):
            let end = management?.endsOn.map {
                [SubscriptionDetails.Row(label: .ends, value: SubscriptionCopy.date($0, clock: clock))]
            } ?? []
            return .subscription(SubscriptionDetails(
                plan: plan, planLine: planLine, chip: .paymentDueChip, chipTone: .stop,
                rows: [.init(label: .paymentDue, value: SubscriptionCopy.paymentDueLine(due, clock: clock))] + end + includes,
                banner: SubscriptionCopy.bannerBody(payBy: due.payBy, clock: clock),
                methodTitle: SubscriptionCopy.methodTitle(method),
                methodDetail: SubscriptionCopy.declinedOn(due.declinedOn, clock: clock), methodDetailIsProblem: true,
                updateIsPrimary: true, canChangePlan: management == nil, canCancel: management?.endsOn == nil, endsOn: due.periodEndsOn,
                cancelNote: SubscriptionCopy.cancelNote(endsOn: due.periodEndsOn, clock: clock)))
        case .cancelled(_, let endsOn):
            return .subscription(SubscriptionDetails(
                plan: plan, planLine: planLine, chip: .cancelledChip, chipTone: .wait,
                rows: [.init(label: .ends, value: SubscriptionCopy.endsLine(endsOn, clock: clock))] + includes,
                banner: nil, methodTitle: SubscriptionCopy.methodTitle(method),
                methodDetail: SubscriptionCopy.methodDetail(method), methodDetailIsProblem: false,
                updateIsPrimary: false, canChangePlan: management?.condition == "ending" && management?.grantFundedPlan == nil, canCancel: false, endsOn: endsOn, cancelNote: nil))
        }
    }
}

/// The Subscription page of a subscription the owner has (FR-012, FR-017).
struct SubscriptionDetails: Equatable {
    struct Row: Equatable {
        let label: SubscriptionCopy
        let value: String
    }

    let plan: SubscriptionPlan
    /// The plan with its price, as the list gives them: "Plus, $20 a month".
    let planLine: String
    let chip: SubscriptionCopy
    let chipTone: Tokens.Tone
    /// The rows under the plan: the next payment, the payment due or the
    /// end date, then what the plan includes.
    let rows: [Row]
    /// The failed payment's banner, under its fixed heading (FR-017).
    let banner: String?
    let methodTitle: String
    let methodDetail: String?
    /// The payment method's second line says it was declined.
    let methodDetailIsProblem: Bool
    let updateIsPrimary: Bool
    let canChangePlan: Bool
    let canCancel: Bool
    /// The day the subscription ends if cancelled now, when known.
    let endsOn: Date?
    let cancelNote: String?
}

/// The Subscription page and its sheets: choosing a plan and paying in the
/// browser (FR-007 to FR-011), the receipts (FR-012, FR-013), Change plan
/// and Cancel subscription, which the service carries out (FR-014, FR-015),
/// and Update payment method through Stripe's customer portal (FR-013,
/// FR-018). It lives as long as the signed-in window, so Checkout still
/// waits when the owner looks at another tab.
///
/// Stripe's pages open in the default browser; the app never sees a card
/// (FR-016). Their URLs are passed to the browser and nowhere else.
/// Receipts are kept in this model only, never on disk (ADR 0023).
@MainActor
@Observable
final class SubscriptionPageModel {
    enum Sheet: Equatable {
        /// The plan and the ways to pay, before anything opens (FR-008).
        case subscribe(SubscriptionPlan)
        /// Checkout is open in the browser (FR-010).
        case waiting(SubscriptionPlan)
        /// The payment went through (FR-010).
        case subscribed(SubscriptionPlan)
        /// The three plans, the current one marked (FR-014).
        case changePlan
        /// Cancel subscription asks once (FR-015).
        case confirmCancel
        case review(SubscriptionChangeReview)
    }

    /// The receipts list: being read, read (newest first), or not readable,
    /// when View receipts opens Stripe's portal instead.
    enum Receipts: Equatable {
        case loading
        case loaded([SubscriptionReceipt])
        case failed
    }

    /// What the receipts are read again for: the subscription the page shows
    /// and each answer of the service, also one that changed nothing.
    struct ReceiptsKey: Equatable {
        let snapshot: SubscriptionSnapshot
        let answers: Int
    }

    /// A call that failed, so Try again can make it again.
    private enum Call: Equatable {
        case checkout(SubscriptionPlan)
        case cancelCheckout
        case portal(SubscriptionPortalFlow?)
        case changePlan(SubscriptionPlan)
        case cancelSubscription
        case review(SubscriptionChangeOperation, SubscriptionPlan?)
        case confirmReview
        case reviewCancellation
        case page(URL)
    }

    let subscription: SubscriptionModel
    private(set) var sheet: Sheet?
    /// A call to the service is under way; the buttons that make one wait.
    private(set) var isWorking = false
    private(set) var failure: SubscriptionCopy?
    private(set) var receipts: Receipts = .loading
    private(set) var settlements: [SubscriptionSettlement] = []

    @ObservationIgnored private var failedCall: Call?
    @ObservationIgnored private var receiptReads = 0
    @ObservationIgnored private let log = Log(component: "subscription")
    @ObservationIgnored private let service: any SubscriptionServiceClient
    @ObservationIgnored private let openURL: @MainActor (URL) -> Bool
    @ObservationIgnored private let pollInterval: Duration

    init(
        subscription: SubscriptionModel, service: any SubscriptionServiceClient,
        openURL: @escaping @MainActor (URL) -> Bool, pollInterval: Duration = .seconds(3)
    ) {
        self.subscription = subscription
        self.service = service
        self.openURL = openURL
        self.pollInterval = pollInterval
    }

    var content: SubscriptionPageContent {
        .make(subscription.snapshot, plans: subscription.plans, clock: subscription.clock)
    }

    /// A provider-managed subscription still belongs to the owner, including
    /// when a released client would decode its state as No subscription.
    var restrictedStatus: String? {
        guard let management = subscription.snapshot.management else { return nil }
        let label: String
        switch management.condition {
        case "paused": label = "Payments paused"
        case "custom_end": label = "Scheduled to end"
        case "payment_due":
            if case .paymentDue = subscription.state { return nil }
            label = "Payment due"
        case "renewing", "ending", "ended": return nil
        default: label = "Subscription needs review"
        }
        let date = management.date.map { SubscriptionCopy.date($0, clock: subscription.clock) }
        return date.map { "\(label) · \($0)" } ?? label
    }

    // MARK: the plans (FR-007)

    /// The plans to choose from, in the service's order.
    var offeredPlans: [SubscriptionPlanDetails] { subscription.offeredPlans }

    /// The plans have been asked for and there is none to show: the read
    /// failed and the Mac has no list kept from before.
    var plansUnreadable: Bool { subscription.plansRead && offeredPlans.isEmpty }

    /// Reads the plans, each time the page opens and on Try again. A read
    /// that fails leaves the list the Mac had.
    func loadPlans() async { await subscription.refreshPlans() }

    /// What the page reads when it opens: the subscription and the plans,
    /// so a change of plan features shows there at once (FR-197).
    func loadOnOpen() async {
        await subscription.refresh()
        await loadPlans()
    }

    /// Whether Try again is offered with the failure.
    var canRetry: Bool { failedCall != nil }

    // MARK: choosing and paying (FR-007 to FR-011)

    /// Choose on a plan card opens the sheet that names it.
    func choose(_ plan: SubscriptionPlan) {
        clearFailure()
        sheet = .subscribe(plan)
    }

    /// Closes a sheet that has nothing open in the browser. Waiting for
    /// Checkout closes only through Cancel, which expires the session; a
    /// plan change or a cancel under way finishes first.
    func dismiss() {
        if case .waiting = sheet { return }
        if isWorking { return }
        clearFailure()
        sheet = nil
    }

    /// Opens Checkout for the sheet's plan in the browser and waits (FR-009).
    func continueToCheckout() async {
        guard case .subscribe(let plan) = sheet else { return }
        await checkout(plan)
    }

    /// Opens the same Checkout again: the service answers with the owner's
    /// open session for the plan, so this never starts a second one (FR-011).
    func openCheckoutAgain() async {
        guard case .waiting(let plan) = sheet else { return }
        await checkout(plan)
    }

    private func checkout(_ plan: SubscriptionPlan) async {
        // A second press while the first is under way does nothing (FR-011).
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        clearFailure()
        do {
            let checkout = try await service.openCheckout(for: plan)
            sheet = .waiting(plan)
            if !openURL(checkout.url) { fail(.browserFailed, retry: .checkout(plan)) }
        } catch SubscriptionServiceError.alreadySubscribed {
            sheet = nil
            failure = .alreadySubscribed
            await subscription.refresh()
        } catch {
            fail(error, retry: .checkout(plan))
        }
    }

    /// Cancel while waiting expires the open Checkout, so nothing is charged,
    /// and closes the sheet (FR-010). A payment that went through first is
    /// kept, and shown.
    func cancelCheckout() async {
        guard case .waiting = sheet, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        clearFailure()
        do {
            try await service.cancelCheckout()
        } catch {
            fail(error, retry: .cancelCheckout)
            return
        }
        sheet = nil
        await subscription.refresh()
        if let plan = subscription.currentPlan { sheet = .subscribed(plan) }
    }

    /// While Checkout is open, reads the subscription every `pollInterval`
    /// until it is paid or the sheet closes; the sheet then says so by
    /// itself (FR-010). The app also reads it each time it comes to the
    /// front, which is when the owner returns from the browser.
    func waitForPayment() async {
        while case .waiting = sheet, !Task.isCancelled {
            await subscription.refresh()
            noteSubscription()
            guard case .waiting = sheet else { return }
            do { try await Task.sleep(for: pollInterval) } catch { return }
        }
    }

    /// Moves a waiting sheet to "You're on [plan]" once the subscription the
    /// Mac knows of has a plan.
    func noteSubscription() {
        guard case .waiting = sheet, let plan = subscription.currentPlan else { return }
        clearFailure()
        sheet = .subscribed(plan)
    }

    // MARK: receipts (FR-012, FR-013)

    /// While the page shows a subscription, what its receipts are read for.
    var receiptsKey: ReceiptsKey? {
        if case .choose = content, subscription.snapshot.management == nil { return nil }
        return ReceiptsKey(snapshot: subscription.snapshot, answers: subscription.answers)
    }

    /// Reads the receipts, newest first, while the page shows a subscription.
    /// A list already shown stays until the new one comes; only the latest
    /// read is shown. A read that fails leaves View receipts.
    func loadReceipts() async {
        guard receiptsKey != nil else { return }
        receiptReads += 1
        let read = receiptReads
        do {
            let history = try await service.billingHistory()
            guard read == receiptReads else { return }
            settlements = history.settlements
            receipts = .loaded(history.receipts.sorted { $0.paidOn > $1.paidOn })
        } catch {
            guard read == receiptReads, !(error is CancellationError) else { return }
            log.warning("the receipts could not be read: \(error.localizedDescription)")
            receipts = .failed
        }
    }

    /// View opens the receipt's Stripe page in the browser (FR-013).
    func viewReceipt(_ receipt: SubscriptionReceipt) { openPage(receipt.url) }

    private func openPage(_ url: URL) {
        clearFailure()
        if !openURL(url) { fail(.browserFailed, retry: .page(url)) }
    }

    /// When the receipts cannot be read, opens Stripe's portal at its front
    /// page, which lists them.
    func viewReceipts() async { await openPortal(nil) }

    // MARK: changing the plan and cancelling (FR-014, FR-015)

    func showChangePlan() {
        clearFailure()
        sheet = .changePlan
    }

    /// Choosing another plan changes the subscription to it; the difference
    /// in price is on the next payment (FR-014).
    func changePlan(to plan: SubscriptionPlan) async {
        guard plan != subscription.currentPlan, await readManagementIfNeeded(retry: .changePlan(plan)) else { return }
        if let management = subscription.snapshot.management {
            guard management.condition == "ending" || management.condition == "renewing" else { return }
            await review(management.condition == "ending" ? .switchPlan : .change, plan: plan)
            return
        }
        await manage(.changePlan(plan)) { [service] in try await service.changePlan(to: plan) }
    }

    func review(_ operation: SubscriptionChangeOperation, plan: SubscriptionPlan? = nil) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        clearFailure()
        do {
            sheet = .review(try await service.review(operation, plan: plan))
        } catch SubscriptionServiceError.reviewUnavailable {
            sheet = nil
            failure = .reviewUnavailable
            await subscription.refresh()
        } catch {
            fail(error, retry: .review(operation, plan))
        }
    }

    func confirmReview() async {
        guard case .review(let terms) = sheet else { return }
        await manage(.confirmReview) { [service] in try await service.confirm(terms.token) }
    }

    func reviewCancellation() async {
        guard await readManagementIfNeeded(retry: .reviewCancellation) else { return }
        if subscription.snapshot.management != nil { await review(.cancel) }
        else { askToCancel() }
    }

    /// An old disk snapshot cannot say which billing routes the account host
    /// supports. Ask it before offering the legacy change or cancellation.
    private func readManagementIfNeeded(retry call: Call) async -> Bool {
        guard !isWorking else { return false }
        if subscription.snapshot.management != nil { return true }
        isWorking = true
        defer { isWorking = false }
        do {
            let answer = try await service.subscription()
            if answer.management != nil { await subscription.adopt(answer) }
            return true
        } catch {
            fail(error, retry: call)
            return false
        }
    }

    func askToCancel() {
        clearFailure()
        sheet = .confirmCancel
    }

    /// Confirming cancels the subscription at the end of the paid period
    /// (FR-015).
    func confirmCancel() async {
        await manage(.cancelSubscription) { [service] in try await service.cancelSubscription() }
    }

    /// Makes a plan change or a cancel, shows and keeps the subscription the
    /// service answers with, and closes the sheet. When the service finds no
    /// subscription to change, the sheet closes and the subscription is read
    /// again.
    private func manage(_ call: Call, _ perform: @Sendable () async throws -> SubscriptionSnapshot) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        clearFailure()
        do {
            let answer = try await perform()
            await subscription.adopt(answer)
            sheet = nil
        } catch SubscriptionServiceError.nothingToManage {
            sheet = nil
            failure = .nothingToManage
            await subscription.refresh()
        } catch {
            if error as? SubscriptionServiceError == .reviewUnavailable {
                sheet = nil
                failure = .reviewUnavailable
                await subscription.refresh()
            } else {
                fail(error, retry: call)
            }
        }
    }

    // MARK: Stripe's customer portal (FR-013, FR-018)

    /// Opens Stripe's page for changing the payment method. Returns whether
    /// it opened; when not, `failure` says why.
    @discardableResult
    func updatePaymentMethod() async -> Bool { await openPortal(.paymentMethodUpdate) }

    @discardableResult
    private func openPortal(_ flow: SubscriptionPortalFlow?) async -> Bool {
        guard !isWorking else { return false }
        isWorking = true
        defer { isWorking = false }
        clearFailure()
        do {
            let url = try await service.openPortal(flow)
            guard openURL(url) else {
                fail(.browserFailed, retry: .portal(flow))
                return false
            }
            return true
        } catch {
            fail(error, retry: .portal(flow))
            return false
        }
    }

    // MARK: failures

    /// Makes the failed call again.
    func retry() async {
        guard let call = failedCall else { return }
        switch call {
        case .checkout(let plan): await checkout(plan)
        case .cancelCheckout: await cancelCheckout()
        case .portal(let flow): await openPortal(flow)
        case .changePlan(let plan): await changePlan(to: plan)
        case .cancelSubscription: await confirmCancel()
        case .review(let operation, let plan): await review(operation, plan: plan)
        case .confirmReview: await confirmReview()
        case .reviewCancellation: await reviewCancellation()
        case .page(let url): openPage(url)
        }
    }

    func clearFailure() {
        failure = nil
        failedCall = nil
    }

    private func fail(_ error: any Error, retry call: Call) {
        if error is CancellationError { return }
        let copy = (error as? SubscriptionServiceError).map(SubscriptionCopy.failure) ?? .unreachable
        fail(copy, retry: call)
    }

    private func fail(_ copy: SubscriptionCopy, retry call: Call) {
        failure = copy
        let retryable: Set<SubscriptionCopy> = [.checkoutSettling, .stripeFailed, .unreachable, .invalidResponse, .browserFailed]
        failedCall = retryable.contains(copy) ? call : nil
    }
}
