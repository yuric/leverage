import Foundation
import LeverageKit
import Observation

/// What the Subscription page shows for the subscription this Mac knows of:
/// the plans to choose from (FR-007), or the subscription (FR-012, FR-017).
enum SubscriptionPageContent: Equatable {
    case choose
    case subscription(SubscriptionDetails)

    static func make(_ snapshot: SubscriptionSnapshot, clock: SubscriptionClock) -> SubscriptionPageContent {
        let state = snapshot.state
        guard let plan = SubscriptionModel.currentPlan(of: state, clock: clock) else { return .choose }
        let method = snapshot.paymentMethod
        let includes = SubscriptionDetails.Row(label: .includes, value: SubscriptionCopy.includesLine(plan))
        switch state {
        case .none:
            return .choose
        case .active(_, let renewsOn):
            return .subscription(SubscriptionDetails(
                plan: plan, chip: .activeChip, chipTone: .done,
                rows: [.init(label: .nextPayment, value: SubscriptionCopy.nextPaymentLine(plan, on: renewsOn, clock: clock)), includes],
                banner: nil, methodTitle: SubscriptionCopy.methodTitle(method),
                methodDetail: SubscriptionCopy.methodDetail(method), methodDetailIsProblem: false,
                updateIsPrimary: false, canChangePlan: true, canCancel: true, endsOn: renewsOn,
                cancelNote: SubscriptionCopy.cancelNote(endsOn: renewsOn, clock: clock)))
        case .paymentDue(let due):
            return .subscription(SubscriptionDetails(
                plan: plan, chip: .paymentDueChip, chipTone: .stop,
                rows: [.init(label: .paymentDue, value: SubscriptionCopy.paymentDueLine(due, clock: clock)), includes],
                banner: SubscriptionCopy.bannerBody(payBy: due.payBy, clock: clock),
                methodTitle: SubscriptionCopy.methodTitle(method),
                methodDetail: SubscriptionCopy.declinedOn(due.declinedOn, clock: clock), methodDetailIsProblem: true,
                updateIsPrimary: true, canChangePlan: true, canCancel: true, endsOn: nil,
                cancelNote: SubscriptionCopy.cancelNote(endsOn: nil, clock: clock)))
        case .cancelled(_, let endsOn):
            return .subscription(SubscriptionDetails(
                plan: plan, chip: .cancelledChip, chipTone: .wait,
                rows: [.init(label: .ends, value: SubscriptionCopy.endsLine(endsOn, clock: clock)), includes],
                banner: nil, methodTitle: SubscriptionCopy.methodTitle(method),
                methodDetail: SubscriptionCopy.methodDetail(method), methodDetailIsProblem: false,
                updateIsPrimary: false, canChangePlan: false, canCancel: false, endsOn: endsOn, cancelNote: nil))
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

    var planLine: String { SubscriptionCopy.planWithPrice(plan) }
}

/// The Subscription page and its sheets: choosing a plan and paying in the
/// browser (FR-007 to FR-011), and Update payment method, receipts, Change
/// plan and Cancel subscription through Stripe's customer portal (FR-012 to
/// FR-015, FR-018). It lives as long as the signed-in window, so Checkout
/// still waits when the owner looks at another tab.
///
/// Stripe's pages open in the default browser; the app never sees a card
/// (FR-016). Their URLs are passed to the browser and nowhere else.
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
    }

    /// A call that failed, so Try again can make it again.
    private enum Call: Equatable {
        case checkout(SubscriptionPlan)
        case cancelCheckout
        case portal(SubscriptionPortalFlow?)
    }

    let subscription: SubscriptionModel
    private(set) var sheet: Sheet?
    /// A call to the service is under way; the buttons that make one wait.
    private(set) var isWorking = false
    private(set) var failure: SubscriptionCopy?

    @ObservationIgnored private var failedCall: Call?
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

    var content: SubscriptionPageContent { .make(subscription.snapshot, clock: subscription.clock) }

    /// Whether Try again is offered with the failure.
    var canRetry: Bool { failedCall != nil }

    // MARK: choosing and paying (FR-007 to FR-011)

    /// Choose on a plan card opens the sheet that names it.
    func choose(_ plan: SubscriptionPlan) {
        clearFailure()
        sheet = .subscribe(plan)
    }

    /// Closes a sheet that has nothing open in the browser. Waiting for
    /// Checkout closes only through Cancel, which expires the session.
    func dismiss() {
        if case .waiting = sheet { return }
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

    // MARK: Stripe's customer portal (FR-012 to FR-015, FR-018)

    /// Opens Stripe's page for changing the payment method. Returns whether
    /// it opened; when not, `failure` says why.
    @discardableResult
    func updatePaymentMethod() async -> Bool { await openPortal(.paymentMethodUpdate) }

    /// Opens Stripe's portal at its front page, which lists the receipts.
    func viewReceipts() async { await openPortal(nil) }

    func showChangePlan() {
        clearFailure()
        sheet = .changePlan
    }

    /// Choosing another plan opens Stripe's page for changing the plan,
    /// where the owner confirms it (FR-014). The service opens that page
    /// without a plan, so Stripe asks for the plan again.
    func changePlan(to plan: SubscriptionPlan) async {
        guard plan != subscription.currentPlan else { return }
        if await openPortal(.subscriptionUpdate) { sheet = nil }
    }

    func askToCancel() {
        clearFailure()
        sheet = .confirmCancel
    }

    /// Confirming opens Stripe's page for cancelling at the end of the paid
    /// period, where Stripe confirms it (FR-015).
    func confirmCancel() async {
        if await openPortal(.subscriptionCancel) { sheet = nil }
    }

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
        let retryable: Set<SubscriptionCopy> = [.stripeFailed, .unreachable, .invalidResponse, .browserFailed]
        failedCall = retryable.contains(copy) ? call : nil
    }
}
