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
    private(set) var sheet: Sheet? {
        didSet { if case .waiting = sheet {} else { checkoutPaid = false } }
    }
    /// A call to the service is under way; the buttons that make one wait.
    private(set) var isWorking = false
    private(set) var failure: SubscriptionCopy?
    /// Stripe's invoice page for an upgrade that was not paid, when the
    /// service named one. It lives and dies with `failure`.
    private(set) var invoiceURL: URL?
    /// The failure is an upgrade that was not paid: the plan has not changed,
    /// and the owner can update the payment method or pay on the invoice.
    var offersPaymentFix: Bool {
        switch failure {
        case .upgradeDeclined, .upgradeDeclinedNoInvoice, .upgradeNeedsAuthentication, .upgradeNeedsAuthenticationNoInvoice:
            true
        default:
            false
        }
    }
    /// When the bank asks for confirmation, paying on Stripe's page comes first.
    var prefersPayInvoiceFirst: Bool {
        failure == .upgradeNeedsAuthentication || failure == .upgradeNeedsAuthenticationNoInvoice
    }
    private(set) var receipts: Receipts = .loading
    private(set) var settlements: [SubscriptionSettlement] = []

    /// The service confirmed the waiting sheet's Checkout paid while the
    /// subscription read shows no plan yet, as with a slow webhook, or none
    /// at all, as when it has already ended. The sheet keeps reading, and
    /// the owner can close it with Done.
    private(set) var checkoutPaid = false

    @ObservationIgnored private var failedCall: Call?
    /// The subscription state when an upgrade was not paid; once a later
    /// refresh moves off it (e.g. the invoice was paid), the banner clears.
    @ObservationIgnored private var unpaidUpgradeState: SubscriptionState?
    /// The Checkout the waiting sheet waits for, as the service answered it;
    /// its attempt id, or else its plan and expiry, name it to the service.
    /// Kept in memory only, like the sheet.
    @ObservationIgnored private var waitingCheckout: SubscriptionCheckout?
    @ObservationIgnored private var receiptReads = 0
    @ObservationIgnored private let log = Log(component: "subscription")
    @ObservationIgnored private let base: any SubscriptionServiceClient
    @ObservationIgnored private let openURL: @MainActor (URL) -> Bool
    @ObservationIgnored private let pollInterval: Duration

    /// A refusal of the hosted session by any of the page's calls reaches
    /// `subscription.signedOut()`, as one of its own reads does. Each action
    /// is bound to the session it starts in (`session()`).
    init(
        subscription: SubscriptionModel, service: any SubscriptionServiceClient,
        openURL: @escaping @MainActor (URL) -> Bool, pollInterval: Duration = .seconds(3)
    ) {
        self.subscription = subscription
        base = service
        self.openURL = openURL
        self.pollInterval = pollInterval
    }

    /// The service for one action, bound to this page's session as it is
    /// now, so a call sent later carries that session's bearer and never
    /// another sign-in's. A session that ended sends nothing: the action
    /// stops as if cancelled.
    private func session() throws -> any SubscriptionServiceClient {
        guard subscription.isCurrent else { throw CancellationError() }
        return SignedOutWatch(base: base.bound()) { [weak subscription] in subscription?.signedOut() }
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

    /// This build has no subscription service (every build but the public
    /// one), which is not the service being unreachable: the page says so
    /// and offers no Try again.
    var hasNoService: Bool { !base.isAvailable }

    /// Reads the plans, each time the page opens and on Try again. A read
    /// that fails leaves the list the Mac had.
    func loadPlans() async { await subscription.refreshPlans() }

    /// What the page reads when it opens: the subscription and the plans,
    /// so a change of plan features shows there at once (FR-197).
    func loadOnOpen() async {
        noteSubscription()
        await subscription.refresh()
        noteSubscription()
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

    /// Closes the sheet when its call finishes. A waiting Checkout can also
    /// be dismissed with Done as soon as the service confirms payment.
    func dismiss() {
        switch sheet {
        case .waiting:
            guard checkoutPaid else { return }
        case .subscribed:
            break
        default:
            guard !isWorking else { return }
        }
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
        let fromWaiting = if case .waiting = sheet { true } else { false }
        do {
            let checkout = try await session().openCheckout(for: plan)
            // A session that ended meanwhile opens no page in the browser.
            guard subscription.isCurrent else { return }
            sheet = .waiting(plan)
            if checkout != waitingCheckout { checkoutPaid = false }
            waitingCheckout = checkout
            if !openURL(checkout.url) { fail(.browserFailed, retry: .checkout(plan)) }
        } catch SubscriptionServiceError.alreadySubscribed where fromWaiting {
            // The Checkout the sheet waits on was paid: the sheet stays
            // through the read and shows the plan, or waits for it.
            await subscription.refresh()
            noteSubscription()
        } catch SubscriptionServiceError.alreadySubscribed {
            sheet = nil
            failure = .alreadySubscribed
            await subscription.refresh()
        } catch {
            fail(error, retry: .checkout(plan))
        }
    }

    /// Cancel while waiting expires the sheet's own Checkout, so nothing is
    /// charged, and closes the sheet once the service confirms the expiry
    /// (FR-010). It names that Checkout, so a newer one opened elsewhere
    /// stays open. When a payment won the race the sheet keeps waiting, and
    /// the poll shows the plan. A Cancel the service cannot confirm keeps
    /// the sheet, with the failure and Try again.
    func cancelCheckout() async {
        guard case .waiting = sheet, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        clearFailure()
        // A Checkout an older service named no attempt for cannot be ended
        // from here without ending whichever is open, perhaps another Mac's:
        // the Cancel is not confirmed, and the sheet ends when it expires.
        guard let checkout = waitingCheckout, checkout.attempt != nil else {
            fail(SubscriptionServiceError.invalidResponse, retry: .cancelCheckout)
            return
        }
        let outcome: SubscriptionCheckoutStatus
        do {
            outcome = try await session().cancelCheckout(checkout)
        } catch {
            // A payment shown meanwhile has moved the sheet on: nothing is
            // left for Try again to cancel.
            guard case .waiting = sheet else { return }
            fail(error, retry: .cancelCheckout)
            return
        }
        guard case .waiting = sheet else { return }
        switch outcome {
        case .expired:
            sheet = nil
            await subscription.refresh()
            if let plan = subscription.currentPlan { sheet = .subscribed(plan) }
        case .complete:
            checkoutPaid = true
            await subscription.refresh()
            noteSubscription()
        case .open:
            fail(SubscriptionServiceError.invalidResponse, retry: .cancelCheckout)
        }
    }

    /// While Checkout is open, checks on it every `pollInterval` until the
    /// sheet moves on (FR-010). The app also reads the subscription each
    /// time it comes to the front, which is when the owner returns from the
    /// browser.
    func waitForPayment() async {
        while case .waiting = sheet, !Task.isCancelled {
            await checkWaiting()
            guard case .waiting = sheet else { return }
            do { try await Task.sleep(for: pollInterval) } catch { return }
        }
    }

    /// One check of the waiting sheet. It only reads: the app ends a
    /// Checkout only on the owner's Cancel, and no time on this Mac's clock
    /// moves the sheet, so a wrong clock never closes it early and a newer
    /// Checkout opened elsewhere is never ended. The sheet's moves:
    ///
    /// | While waiting                                     | The sheet                                |
    /// | ------------------------------------------------- | ---------------------------------------- |
    /// | the subscription read shows a plan                | "You're on [plan]"; any message cleared  |
    /// | the service says its Checkout expired, and a     | closes, back to the plans; any message   |
    /// |   later read that worked shows no plan            |   cleared                                |
    /// | its Checkout is open or paid, or the service      | keeps waiting                            |
    /// |   cannot name it (none, or more than one)         |                                          |
    /// | a newer Checkout replaced its own                 | as when its own expired                  |
    /// | a read fails or is refused, as after sign-out     | keeps waiting, nothing said              |
    /// | a Cancel or Open checkout again is under way      | is left to that call                     |
    /// | its Checkout has no attempt id and no expiry, so  | waits for the payment or Cancel          |
    /// |   cannot be named                                 |                                          |
    /// | Cancel confirms the expiry                        | closes, or "You're on [plan]"            |
    /// | Cancel or a read finds the Checkout paid, and no  | keeps waiting for the plan, and Done     |
    /// |   plan shows                                      |   closes it                              |
    /// | Open checkout again answered already subscribed   | keeps waiting through the read for the   |
    /// |                                                   |   plan                                   |
    /// | Cancel fails or cannot be confirmed, or its       | keeps waiting, the failure and Try again |
    /// |   Checkout has no attempt id                      |                                          |
    /// | a payment shows while a Cancel is under way       | "You're on [plan]"; the Cancel's answer, |
    /// |                                                   |   failure or not, is then dropped        |
    ///
    /// An answer about a Checkout the owner has since reopened is set aside.
    func checkWaiting() async {
        guard case .waiting = sheet, !isWorking else { return }
        let checkout = waitingCheckout
        let ended = await checkoutEnded(checkout)
        let read = await subscription.refresh()
        noteSubscription()
        guard ended, read, case .waiting = sheet, !isWorking, waitingCheckout == checkout,
              subscription.currentPlan == nil
        else { return }
        clearFailure()
        sheet = nil
    }

    /// Whether the service says `checkout` expired with nothing paid. False
    /// when it is open or paid, when the service cannot name it, and when
    /// the read fails: only a definite expiry closes the sheet.
    private func checkoutEnded(_ checkout: SubscriptionCheckout?) async -> Bool {
        guard let checkout, checkout.attempt != nil || checkout.expiresAt != nil else { return false }
        do {
            switch try await session().checkoutStatus(of: checkout) {
            case .expired: return true
            case .complete:
                if waitingCheckout == checkout { checkoutPaid = true }
                return false
            case .open, nil: return false
            }
        } catch {
            if !(error is CancellationError) { log.warning("the Checkout could not be read: \(error.localizedDescription)") }
            return false
        }
    }

    /// Moves a waiting sheet to "You're on [plan]" once the subscription the
    /// Mac knows of has a plan, and clears an unpaid-upgrade banner once a
    /// refresh reflects a changed subscription state.
    func noteSubscription() {
        if offersPaymentFix, let previous = unpaidUpgradeState, subscription.state != previous {
            clearFailure()
        }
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
            let history = try await session().billingHistory()
            guard read == receiptReads, subscription.isCurrent else { return }
            settlements = history.settlements
            receipts = .loaded(history.receipts.sorted { $0.paidOn > $1.paidOn })
        } catch {
            guard read == receiptReads, subscription.isCurrent, !(error is CancellationError) else { return }
            log.warning("the receipts could not be read: \(error.localizedDescription)")
            receipts = .failed
        }
    }

    /// View opens the receipt's Stripe page in the browser (FR-013).
    func viewReceipt(_ receipt: SubscriptionReceipt) { openPage(receipt.url) }

    private func openPage(_ url: URL) {
        clearFailure()
        guard subscription.isCurrent else { return }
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

    /// Choosing another plan changes the subscription to it. An upgrade is
    /// charged at once, and the plan changes only once it is paid; a
    /// downgrade is credited on the next payment (FR-014, ADR 0053).
    func changePlan(to plan: SubscriptionPlan) async {
        guard plan != subscription.currentPlan,
              let client = await managementSession(retry: .changePlan(plan)) else { return }
        if let management = subscription.snapshot.management {
            guard management.condition == "ending" || management.condition == "renewing" else { return }
            await review(management.condition == "ending" ? .switchPlan : .change, plan: plan, using: client)
            return
        }
        await manage(.changePlan(plan), using: client, targetPlan: plan) { try await $0.changePlan(to: plan) }
    }

    func review(_ operation: SubscriptionChangeOperation, plan: SubscriptionPlan? = nil) async {
        await review(operation, plan: plan, using: nil)
    }

    private func review(
        _ operation: SubscriptionChangeOperation, plan: SubscriptionPlan? = nil,
        using client: (any SubscriptionServiceClient)?
    ) async {
        guard !isWorking, subscription.isCurrent else { return }
        isWorking = true
        defer { isWorking = false }
        clearFailure()
        do {
            let terms = try await (client ?? session()).review(operation, plan: plan)
            guard subscription.isCurrent else { return }
            sheet = .review(terms)
        } catch SubscriptionServiceError.reviewUnavailable {
            guard subscription.isCurrent else { return }
            sheet = nil
            failure = .reviewUnavailable
            await subscription.refresh()
        } catch {
            fail(error, retry: .review(operation, plan))
        }
    }

    func confirmReview() async {
        guard case .review(let terms) = sheet else { return }
        await manage(.confirmReview, targetPlan: terms.plan) { try await $0.confirm(terms.token) }
    }

    func reviewCancellation() async {
        guard let client = await managementSession(retry: .reviewCancellation), subscription.isCurrent else { return }
        if subscription.snapshot.management != nil { await review(.cancel, using: client) }
        else { askToCancel() }
    }

    /// An old disk snapshot cannot say which billing routes the account host
    /// supports. Ask it before offering the legacy change or cancellation.
    /// The action continues on the same bearer as that read.
    private func managementSession(retry call: Call) async -> (any SubscriptionServiceClient)? {
        guard !isWorking else { return nil }
        isWorking = true
        defer { isWorking = false }
        do {
            let client = try session()
            if subscription.snapshot.management == nil {
                let asked = subscription.ticket()
                defer { subscription.answered(asked) }
                let answer = try await client.subscription()
                guard subscription.isCurrent else { return nil }
                if answer.management != nil { await subscription.adopt(answer, asked: asked) }
            }
            return client
        } catch {
            fail(error, retry: call)
            return nil
        }
    }

    func askToCancel() {
        clearFailure()
        sheet = .confirmCancel
    }

    /// Confirming cancels the subscription at the end of the paid period
    /// (FR-015).
    func confirmCancel() async {
        await manage(.cancelSubscription) { try await $0.cancelSubscription() }
    }

    /// Makes a plan change or a cancel, shows and keeps the subscription the
    /// service answers with, and closes the sheet. When the service finds no
    /// subscription to change, the sheet closes and the subscription is read
    /// again.
    private func manage(
        _ call: Call, using client: (any SubscriptionServiceClient)? = nil,
        targetPlan: SubscriptionPlan? = nil,
        _ perform: @Sendable (any SubscriptionServiceClient) async throws -> SubscriptionSnapshot
    ) async {
        guard !isWorking, subscription.isCurrent else { return }
        isWorking = true
        defer { isWorking = false }
        clearFailure()
        do {
            let client = try client ?? session()
            // Its place among the requests is where it was sent.
            let asked = subscription.ticket()
            defer { subscription.answered(asked) }
            let answer = try await perform(client)
            // A session that ended meanwhile keeps and shows nothing.
            guard subscription.isCurrent else { return }
            await subscription.adoptReply(answer, asked: asked)
            sheet = nil
        } catch SubscriptionServiceError.nothingToManage {
            sheet = nil
            failure = .nothingToManage
            await subscription.refresh()
        } catch SubscriptionServiceError.reviewUnavailable {
            guard subscription.isCurrent else { return }
            sheet = nil
            failure = .reviewUnavailable
            await subscription.refresh()
        } catch SubscriptionServiceError.upgradeNotPaid(let needsAuthentication, let invoice) {
            guard subscription.isCurrent else { return }
            sheet = nil
            failure = SubscriptionCopy.failure(.upgradeNotPaid(needsAuthentication: needsAuthentication, invoice: invoice))
            invoiceURL = invoice
            await subscription.refresh()
            guard subscription.isCurrent, offersPaymentFix else { return }
            let isPaymentDue: Bool = if case .paymentDue = subscription.state { true } else { false }
            if subscription.currentPlan == nil || (targetPlan != nil && subscription.currentPlan == targetPlan) || isPaymentDue {
                clearFailure()
            } else {
                unpaidUpgradeState = subscription.state
            }
        } catch {
            fail(error, retry: call)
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
        // Updating the payment method does not settle a pending upgrade by
        // itself (ADR 0053): keep the failure and Stripe's invoice link so the
        // owner can still pay it when they return from the portal.
        if !(flow == .paymentMethodUpdate && offersPaymentFix) { clearFailure() }
        do {
            let url = try await session().openPortal(flow)
            // A session that ended meanwhile opens no page in the browser.
            guard subscription.isCurrent else { return false }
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

    /// Opens the invoice of an upgrade that was not paid.
    func payInvoice() {
        guard subscription.isCurrent, let url = invoiceURL else { return }
        if !openURL(url) { fail(.browserFailed, retry: .page(url)) }
    }

    func clearFailure() {
        failure = nil
        invoiceURL = nil
        unpaidUpgradeState = nil
        failedCall = nil
    }

    private func fail(_ error: any Error, retry call: Call) {
        if error is CancellationError { return }
        let copy = (error as? SubscriptionServiceError).map(SubscriptionCopy.failure) ?? .unreachable
        fail(copy, retry: call)
    }

    private func fail(_ copy: SubscriptionCopy, retry call: Call) {
        failure = copy
        if !offersPaymentFix {
            invoiceURL = nil
            unpaidUpgradeState = nil
        }
        let retryable: Set<SubscriptionCopy> = [.checkoutSettling, .stripeFailed, .unreachable, .invalidResponse, .browserFailed]
        failedCall = retryable.contains(copy) ? call : nil
    }
}

/// A `SubscriptionServiceClient` that lets every call through unchanged and
/// tells `onSignedOut` when one is refused as signed out, as `SessionGuard`
/// does for the local API. The error is still thrown to the caller.
private struct SignedOutWatch: SubscriptionServiceClient {
    let base: any SubscriptionServiceClient
    let onSignedOut: @MainActor @Sendable () -> Void

    private func watched<T: Sendable>(_ call: () async throws -> T) async throws -> T {
        do {
            return try await call()
        } catch SubscriptionServiceError.signedOut {
            await onSignedOut()
            throw SubscriptionServiceError.signedOut
        }
    }

    var isAvailable: Bool { base.isAvailable }

    func subscription() async throws -> SubscriptionSnapshot { try await watched { try await base.subscription() } }

    func plans() async throws -> SubscriptionPlanList { try await watched { try await base.plans() } }

    func openCheckout(for plan: SubscriptionPlan) async throws -> SubscriptionCheckout {
        try await watched { try await base.openCheckout(for: plan) }
    }

    func cancelCheckout(_ checkout: SubscriptionCheckout) async throws -> SubscriptionCheckoutStatus {
        try await watched { try await base.cancelCheckout(checkout) }
    }

    func checkoutStatus(of checkout: SubscriptionCheckout) async throws -> SubscriptionCheckoutStatus? {
        try await watched { try await base.checkoutStatus(of: checkout) }
    }

    func openPortal(_ flow: SubscriptionPortalFlow?) async throws -> URL {
        try await watched { try await base.openPortal(flow) }
    }

    func receipts() async throws -> [SubscriptionReceipt] { try await watched { try await base.receipts() } }

    func billingHistory() async throws -> SubscriptionBillingHistory {
        try await watched { try await base.billingHistory() }
    }

    func review(_ operation: SubscriptionChangeOperation, plan: SubscriptionPlan?) async throws -> SubscriptionChangeReview {
        try await watched { try await base.review(operation, plan: plan) }
    }

    func confirm(_ token: String) async throws -> SubscriptionSnapshot {
        try await watched { try await base.confirm(token) }
    }

    func changePlan(to plan: SubscriptionPlan) async throws -> SubscriptionSnapshot {
        try await watched { try await base.changePlan(to: plan) }
    }

    func cancelSubscription() async throws -> SubscriptionSnapshot {
        try await watched { try await base.cancelSubscription() }
    }
}
