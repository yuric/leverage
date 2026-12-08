import Foundation
import LeverageKit

/// The owner-facing words of Leverage's own subscription: the account row's
/// second line, the menu's plan, the Needs you item of a failed payment, and
/// the Subscription page and its sheets (FR-001, FR-002, FR-007 to FR-018).
/// They always say "subscription", never "account" (FR-025).
///
/// Plans are not named here: a plan's name, price, what it includes and its
/// support line come from the subscription service's plan list.
enum SubscriptionCopy: OwnerFacingCopy {
    case noSubscription, cardDeclined
    case chip, paymentFailedHeading, keepsWorking
    case updatePaymentMethod, openSubscription
    // The plans (FR-007)
    case choosePlanHeading, choosePlanNote, aMonth, support, payWith
    case plansUnreadable, noSubscriptionService
    // Subscribe (FR-008)
    case youCanPayWith, applePay, applePayDetail, link, linkDetail, card, cardDetail, checkoutNote
    case cancel, continueToCheckout
    // Waiting and paid (FR-010)
    case finishPaying, openCheckoutAgain, subscribedChip, done
    // The Subscription page (FR-012 to FR-015)
    case yourSubscription, activeChip, paymentDueChip, cancelledChip
    case plan, changePlan, nextPayment, paymentDue, ends, includes
    case paymentMethod, update, updateNote, noPaymentMethod, otherPaymentMethod
    case receipts, readingReceipts, noReceipts, receiptsNote, viewReceipts, paid, view
    case cancelSubscription, keepSubscription, cancelTitle
    case changePlanTitle, changePlanNote, yourPlan
    case reviewSupport, resumeSubscription, back, confirmRenewal, confirmPlan, checkoutSettling
    case equivalentArchivedPrice
    case grantExplanation, returnToPaid, returnEnding, returnRenewing
    case refundStatus, amountUnverified, refundDestination, invoiceAdjustment
    case reviewPrice, renewsAgain, estimatedAdjustment, chargedNow, creditedNextPayment
    case bannerHeading
    // Failures
    case portalUnavailableDuringGrant
    case notSetUp, stripeFailed, unreachable, signedOut, alreadySubscribed, nothingToManage, invalidResponse, reviewUnavailable
    case browserFailed, tryAgain, opening
    case upgradeDeclined, upgradeDeclinedNoInvoice, upgradeNeedsAuthentication, upgradeNeedsAuthenticationNoInvoice, payOnStripe
    // Plan features (FR-189 to FR-197)
    case featureAgents, featureAPITokens, featureHostedApps, featureChat, featureAnalytics, featureImaginarium
    case seePlans, featureLocked, featureLockedNote, overCount

    var text: String {
        switch self {
        case .noSubscription: "No subscription"
        case .cardDeclined: "Card declined"
        case .chip: "Subscription"
        case .paymentFailedHeading: "Your subscription payment didn't go through"
        case .keepsWorking: "Until then, everything keeps working."
        case .updatePaymentMethod: "Update payment method"
        case .openSubscription: "Open Subscription"
        case .choosePlanHeading: "Choose a subscription"
        case .choosePlanNote: "Every plan includes support. You can change plans or cancel at any time."
        case .aMonth: "a month"
        case .support: "Support"
        case .payWith: "Pay with Apple Pay, Link or a card, through Stripe."
        case .plansUnreadable: "The plans could not be read. Check your connection and try again."
        case .noSubscriptionService: "This build of Leverage has no subscriptions."
        case .youCanPayWith: "You can pay with"
        case .applePay: "Apple Pay"
        case .applePayDetail: "In Safari, with Touch ID or your iPhone"
        case .link: "Link"
        case .linkDetail: "Pay with details you saved with Link"
        case .card: "Credit or debit card"
        case .cardDetail: "Visa, Mastercard, American Express and others"
        case .checkoutNote: "Checkout opens in your browser, on Stripe's secure page. Leverage never sees your card."
        case .cancel: "Cancel"
        case .continueToCheckout: "Continue to checkout"
        case .finishPaying: "Finish paying in your browser"
        case .openCheckoutAgain: "Open checkout again"
        case .subscribedChip: "Subscribed"
        case .done: "Done"
        case .yourSubscription: "Your subscription"
        case .activeChip: "Active"
        case .paymentDueChip: "Payment due"
        case .cancelledChip: "Cancelled"
        case .plan: "Plan"
        case .changePlan: "Change plan"
        case .nextPayment: "Next payment"
        case .paymentDue: "Payment due"
        case .ends: "Ends"
        case .includes: "Includes"
        case .paymentMethod: "Payment method"
        case .update: "Update"
        case .updateNote:
            "Update opens Stripe in your browser, where you can pay with Apple Pay, Link or a card. "
                + "Leverage never sees your card."
        case .noPaymentMethod: "No payment method on file"
        case .otherPaymentMethod: "A payment method kept by Stripe"
        case .receipts: "Receipts"
        case .readingReceipts: "Reading your receipts…"
        case .noReceipts: "No receipts yet."
        case .receiptsNote: "Your receipts could not be read. View receipts opens them in your browser."
        case .viewReceipts: "View receipts"
        case .paid: "Paid"
        case .view: "View"
        case .cancelSubscription: "Cancel subscription"
        case .keepSubscription: "Keep subscription"
        case .cancelTitle: "Cancel subscription?"
        case .changePlanTitle: "Change plan"
        case .changePlanNote: "An upgrade is charged to your payment method at once; a downgrade is credited on your next payment."
        case .yourPlan: "Your plan"
        case .checkoutSettling: "Your previous subscription’s invoice items are being settled. Try Checkout again shortly."
        case .grantExplanation: "Your complimentary upgrade runs through {date}. To choose another plan before then, first return to your paid plan, {plan}."
        case .equivalentArchivedPrice: "Stripe archived the original price. This uses a replacement with the same product, price, billing interval and tax treatment."
        case .returnToPaid: "Return to {plan}"
        case .returnEnding: "Your complimentary upgrade ends now with no charge or credit. The subscription still ends on {date}."
        case .returnRenewing: "Your complimentary upgrade ends now with no charge or credit. Your next billing date stays {date}."
        case .reviewSupport: "Contact support to review this subscription."
        case .resumeSubscription: "Resume subscription"
        case .back: "Back"
        case .confirmRenewal: "Confirm and restart renewal"
        case .confirmPlan: "Confirm plan change"
        case .refundStatus: "Refund · {status}"
        case .amountUnverified: "Amount needs verification."
        case .refundDestination: "{amount} · {destination}"
        case .invoiceAdjustment: "Invoice adjustment: {amount}"
        case .reviewPrice: "{plan}, {price}. Effective {date}."
        case .renewsAgain: "Automatic renewal restarts. Your next billing date is {date}."
        case .estimatedAdjustment: "Estimated adjustment on your next invoice: {amount}."
        case .chargedNow: "Charged now: {amount}. Your new plan starts once this payment goes through."
        case .creditedNextPayment: "Credited on your next payment: {amount}."
        case .upgradeDeclined:
            "Your payment didn't go through, so your plan hasn't changed. Update your payment method, then pay on Stripe's page."
        case .upgradeDeclinedNoInvoice:
            "Your payment didn't go through, so your plan hasn't changed. Update your payment method, then try again later."
        case .upgradeNeedsAuthentication:
            "Your bank needs you to confirm this payment. Finish it on Stripe's page, and your new plan starts once it's paid."
        case .upgradeNeedsAuthenticationNoInvoice:
            "Your bank needs you to confirm this payment. Your new plan starts once it's paid."
        case .payOnStripe: "Pay on Stripe's page"
        case .bannerHeading: "Your subscription payment didn't go through."
        case .notSetUp: "Subscriptions aren't available yet. Everything in Leverage keeps working without one."
        case .stripeFailed: "Stripe could not be reached. Try again."
        case .unreachable: "The subscription service could not be reached. Check your connection and try again."
        case .signedOut: "Sign in to Leverage again to manage your subscription."
        case .alreadySubscribed: "You already have a subscription. Change the plan instead."
        case .portalUnavailableDuringGrant: "The billing portal is unavailable during your complimentary upgrade. Contact support for help."
        case .nothingToManage: "There is no subscription to manage yet."
        case .reviewUnavailable: "This subscription has changed or the review expired. Review its current status before trying again."
        case .invalidResponse: "The subscription service gave an answer Leverage doesn't understand. Try again later."
        case .browserFailed: "Your browser could not be opened. Try again."
        case .tryAgain: "Try again"
        case .opening: "Opening Stripe…"
        case .featureAgents: "Agents"
        case .featureAPITokens: "API tokens"
        case .featureHostedApps: "Hosted apps"
        case .featureChat: "Chat and delegation"
        case .featureAnalytics: "Analytics"
        case .featureImaginarium: "Imaginarium"
        case .seePlans: "See plans"
        case .featureLocked: "Your plan doesn't include {feature}."
        case .featureLockedNote: "Nothing it made before is lost. It shows again when your plan includes it."
        case .overCount: "Over your plan's {count}"
        }
    }

    /// A feature's own name, when the service did not list one (FR-189).
    static func featureName(_ feature: PlanFeature) -> String {
        switch feature {
        case .agents: featureAgents.text
        case .apiTokens: featureAPITokens.text
        case .hostedApps: featureHostedApps.text
        case .chat: featureChat.text
        case .analytics: featureAnalytics.text
        case .imaginarium: featureImaginarium.text
        }
    }

    /// The locked panel's sentence (FR-195): "Your plan doesn't include Analytics."
    static func locked(_ name: String) -> String { featureLocked.filled(["feature": name]) }

    /// "Over your plan's 3", beside the count (FR-194).
    static func over(_ limit: Int) -> String { overCount.filled(["count": String(limit)]) }

    /// How many agents or API tokens there are, the number "Over your plan's
    /// N" stands beside (FR-194): "1 agent", "5 API tokens".
    static func held(_ feature: PlanFeature, count: Int) -> String {
        let (one, many) = feature == .agents ? ("agent", "agents") : ("API token", "API tokens")
        return "\(count) \(count == 1 ? one : many)"
    }

    /// Why Connect or Add token refused one more (FR-193): the plan and its
    /// count, or No subscription's. Only agents and API tokens are counted here.
    static func countRefusal(_ feature: PlanFeature, limit: Int, planName: String?) -> String {
        let (one, many) = feature == .agents ? ("agent", "agents") : ("API token", "API tokens")
        let who = planName.map { "Your plan, \($0)," } ?? "Without a subscription, Leverage"
        guard limit > 0 else { return "\(who) doesn't include \(many). See the plans to add one." }
        let count = limit == 1 ? "1 \(one)" : "up to \(limit) \(many)"
        return "\(who) includes \(count). Remove one to add another, or see the plans."
    }

    /// The plan's price of a month, from the list: "$20", "$7.50". A whole
    /// amount has no ".00".
    static func price(_ details: SubscriptionPlanDetails, clock: SubscriptionClock) -> String {
        formatted(details.majorAmount, currency: details.currency, wholeDigits: 0, clock: clock)
    }

    /// The listed plan's price, if the list has the plan.
    static func price(_ plan: SubscriptionPlan, plans: [SubscriptionPlanDetails], clock: SubscriptionClock) -> String? {
        plans.details(for: plan).map { price($0, clock: clock) }
    }

    /// The plan with its price, as the menu's header shows it: "Plus, $20 a month".
    /// A plan the list does not have is named by its key alone.
    static func planWithPrice(_ plan: SubscriptionPlan, plans: [SubscriptionPlanDetails], clock: SubscriptionClock) -> String {
        guard let price = price(plan, plans: plans, clock: clock) else { return plans.name(for: plan) }
        return "\(plans.name(for: plan)), \(price) \(aMonth.text)"
    }

    static func choose(_ plan: SubscriptionPlan, plans: [SubscriptionPlanDetails]) -> String {
        "Choose \(plans.name(for: plan))"
    }

    static func subscribeTitle(_ plan: SubscriptionPlan, plans: [SubscriptionPlanDetails]) -> String {
        "Subscribe to \(plans.name(for: plan))"
    }

    /// "$20 a month, starting today. Cancel at any time." (FR-008)
    static func startingToday(_ plan: SubscriptionPlan, plans: [SubscriptionPlanDetails], clock: SubscriptionClock) -> String {
        guard let price = price(plan, plans: plans, clock: clock) else { return "Starting today. Cancel at any time." }
        return "\(price) \(aMonth.text), starting today. Cancel at any time."
    }

    /// What the waiting sheet says while Checkout is open (FR-010).
    static func waitingBody(_ plan: SubscriptionPlan, plans: [SubscriptionPlanDetails], clock: SubscriptionClock) -> String {
        "Stripe's checkout for \(planWithPrice(plan, plans: plans, clock: clock)), is open in your browser. "
            + "This window updates by itself when the payment goes through."
    }

    static func youreOn(_ plan: SubscriptionPlan, plans: [SubscriptionPlanDetails]) -> String {
        "You're on \(plans.name(for: plan))"
    }

    /// What the paid sheet says: the price and the next payment's date (FR-010).
    static func subscribedBody(
        _ plan: SubscriptionPlan, plans: [SubscriptionPlanDetails], renewsOn: Date?, email: String?,
        clock: SubscriptionClock
    ) -> String {
        var parts: [String] = []
        if let price = price(plan, plans: plans, clock: clock) { parts.append("\(price) \(aMonth.text).") }
        if let renewsOn { parts.append("Your next payment is on \(date(renewsOn, clock: clock)).") }
        if let email { parts.append("A receipt is on its way to \(email).") }
        return parts.joined(separator: " ")
    }

    /// An amount Stripe reports in the minor unit of a lowercase ISO currency: 1500 is
    /// "¥1,500" in yen and "$15.00" in dollars. Stripe's own units scale it
    /// (`StripeAmountUnits`), never a plan list's, which may be kept from an
    /// older service; nor the locale's display digits (Foundation shows
    /// krona without decimals, yet Stripe bills 5 ISK as 500).
    static func money(cents: Int, currency: String, clock: SubscriptionClock) -> String {
        money(cents: cents, currency: currency, unitsPerMajor: StripeAmountUnits.minorUnitsPerMajor(currency), clock: clock)
    }

    /// The recurring price Stripe reports for a current or reviewed subscription.
    static func recurring(_ amount: Int, _ currency: String, _ interval: String, _ count: Int, clock: SubscriptionClock) -> String {
        let period = count == 1 ? "per \(interval)" : "every \(count) \(interval)s"
        return "\(money(cents: amount, currency: currency, clock: clock)) \(period)"
    }

    /// A plan's price from the list, in the units the list declares for it.
    static func money(_ details: SubscriptionPlanDetails, clock: SubscriptionClock) -> String {
        money(cents: details.amountCents, currency: details.currency, unitsPerMajor: details.minorUnitsPerMajor, clock: clock)
    }

    private static func money(cents: Int, currency: String, unitsPerMajor: Int, clock: SubscriptionClock) -> String {
        let exponent = unitsPerMajor == 1 ? 0 : -2
        let major = Decimal(sign: cents < 0 ? .minus : .plus, exponent: exponent, significand: Decimal(cents.magnitude))
        return formatted(major, currency: currency, wholeDigits: nil, clock: clock)
    }

    /// A major amount in the locale's style for the currency. A whole amount
    /// has `wholeDigits` decimals (the locale's when nil); a fraction is
    /// shown to the cent, never rounded away: "HUF 1,234.56", though the
    /// locale shows forints whole.
    private static func formatted(
        _ major: Decimal, currency: String, wholeDigits: Int?, clock: SubscriptionClock
    ) -> String {
        let code = currency.uppercased()
        let style = Decimal.FormatStyle.Currency(code: code, locale: clock.locale)
        var rounded = Decimal()
        var value = major
        NSDecimalRound(&rounded, &value, 0, .plain)
        if rounded == major {
            return wholeDigits.map { major.formatted(style.precision(.fractionLength($0))) } ?? major.formatted(style)
        }
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = code
        formatter.locale = clock.locale
        return major.formatted(style.precision(.fractionLength(max(formatter.maximumFractionDigits, 2))))
    }

    static func date(_ date: Date, clock: SubscriptionClock) -> String {
        let style = Date.FormatStyle(
            date: .long, time: .omitted, locale: clock.locale, calendar: clock.calendar,
            timeZone: clock.calendar.timeZone)
        return date.formatted(style)
    }

    /// "$21.63 on January 15, 2027": the amount Stripe will charge, with tax,
    /// proration and credit, in the currency the service reports it in;
    /// without one, the plan's price from the list; with neither, the day alone.
    static func nextPaymentLine(
        _ plan: SubscriptionPlan, plans: [SubscriptionPlanDetails], payment: SubscriptionNextPayment?, on day: Date,
        clock: SubscriptionClock
    ) -> String {
        let amount: String?
        if let payment {
            amount = money(cents: payment.amountCents, currency: payment.currency, clock: clock)
        } else if let details = plans.details(for: plan) {
            amount = money(details, clock: clock)
        } else {
            amount = nil
        }
        return amount.map { "\($0) on \(date(day, clock: clock))" } ?? date(day, clock: clock)
    }

    /// A receipt's amount and plan: "$20.00, Plus", or the amount alone when
    /// its price is not one of the plans.
    static func receiptAmount(
        _ receipt: SubscriptionReceipt, plans: [SubscriptionPlanDetails], clock: SubscriptionClock
    ) -> String {
        let amount = money(cents: receipt.amountCents, currency: receipt.currency, clock: clock)
        return receipt.plan.map { "\(amount), \(plans.name(for: $0))" } ?? amount
    }

    /// "$20.00, declined on December 15, 2026"
    static func paymentDueLine(_ due: SubscriptionPaymentDue, clock: SubscriptionClock) -> String {
        "\(money(due, clock: clock)), declined on \(date(due.declinedOn, clock: clock))"
    }

    /// The declined amount in its currency; in dollars from a service that
    /// names none, as before the service sent it.
    private static func money(_ due: SubscriptionPaymentDue, clock: SubscriptionClock) -> String {
        money(cents: due.amountCents, currency: due.currency ?? "usd", clock: clock)
    }

    static func declinedOn(_ day: Date, clock: SubscriptionClock) -> String {
        "Declined on \(date(day, clock: clock))"
    }

    /// "January 15, 2027. No further payment is taken."
    static func endsLine(_ day: Date, clock: SubscriptionClock) -> String {
        "\(date(day, clock: clock)). No further payment is taken."
    }

    /// "Everything in Leverage, and private email support, answered within …",
    /// from the list; nil when the list does not have the plan.
    static func includesLine(_ plan: SubscriptionPlan, plans: [SubscriptionPlanDetails]) -> String? {
        guard let details = plans.details(for: plan) else { return nil }
        let support = details.support
        let lowered = "\(support.prefix(1).lowercased())\(support.dropFirst())"
        // The feature lines come first, then the plan's own (FR-191).
        let lines = details.cardLines
        if lines.isEmpty { return support.isEmpty ? nil : support }
        let included = lines.joined(separator: ", ")
        return support.isEmpty ? included : "\(included), and \(lowered)"
    }

    /// The banner of a failed payment (FR-017).
    static func bannerBody(payBy: Date, clock: SubscriptionClock) -> String {
        "Update your payment method by \(date(payBy, clock: clock)). \(keepsWorking.text)"
    }

    /// The line beside Cancel subscription.
    static func cancelNote(endsOn: Date?, clock: SubscriptionClock) -> String {
        "\(cancelEnds(endsOn, clock: clock)), and you are not charged again. "
            + "Your tasks, rules and history stay on this Mac."
    }

    /// What Cancel subscription asks, once (FR-015).
    static func cancelBody(endsOn: Date?, clock: SubscriptionClock) -> String {
        let ends = endsOn.map { "Your subscription ends on \(date($0, clock: clock))." }
            ?? "Your subscription ends at the end of the period you paid for."
        return "\(ends) No further payment is taken. Your tasks, rules and history stay on this Mac."
    }

    private static func cancelEnds(_ endsOn: Date?, clock: SubscriptionClock) -> String {
        endsOn.map { "Cancelling ends your subscription on \(date($0, clock: clock))" }
            ?? "Cancelling ends your subscription at the end of the period you paid for"
    }

    /// The payment method's first line (FR-012, FR-016): Apple Pay, Link, or
    /// the card's brand and last four digits.
    static func methodTitle(_ method: SubscriptionPaymentMethod?) -> String {
        guard let method else { return noPaymentMethod.text }
        switch method.kind {
        case .applePay: return applePay.text
        case .link: return link.text
        case .card: return cardName(method) ?? card.text
        case .other: return otherPaymentMethod.text
        }
    }

    /// The payment method's second line: a card's expiry date, or the card
    /// behind Apple Pay or Link when Stripe reports it.
    static func methodDetail(_ method: SubscriptionPaymentMethod?) -> String? {
        guard let method else { return nil }
        switch method.kind {
        case .card:
            guard let month = method.expMonth, let year = method.expYear, (1...12).contains(month) else { return nil }
            return "Expires " + String(format: "%02d/%02d", month, year % 100)
        case .applePay, .link: return cardName(method)
        case .other: return nil
        }
    }

    /// "Visa ending in 4242"
    private static func cardName(_ method: SubscriptionPaymentMethod) -> String? {
        guard let last4 = method.last4 else { return nil }
        return "\(brandName(method.brand)) ending in \(last4)"
    }

    private static func brandName(_ brand: String?) -> String {
        switch brand?.lowercased() {
        case "visa": "Visa"
        case "mastercard": "Mastercard"
        case "amex": "American Express"
        case "discover": "Discover"
        case "jcb": "JCB"
        case "diners": "Diners Club"
        case "unionpay": "UnionPay"
        case "cartes_bancaires": "Cartes Bancaires"
        case "eftpos_au": "eftpos"
        default: "Card"
        }
    }

    /// What the owner reads when a call to the service does not work.
    static func failure(_ error: SubscriptionServiceError) -> SubscriptionCopy {
        switch error {
        case .notSetUp: .notSetUp
        case .stripeFailed: .stripeFailed
        case .signedOut: .signedOut
        case .alreadySubscribed: .alreadySubscribed
        case .checkoutSettling: .checkoutSettling
        case .portalUnavailableDuringGrant: .portalUnavailableDuringGrant
        case .nothingToManage: .nothingToManage
        case .reviewUnavailable: .reviewUnavailable
        case .upgradeNotPaid(let needsAuthentication, let invoice):
            switch (needsAuthentication, invoice != nil) {
            case (true, true): .upgradeNeedsAuthentication
            case (true, false): .upgradeNeedsAuthenticationNoInvoice
            case (false, true): .upgradeDeclined
            case (false, false): .upgradeDeclinedNoInvoice
            }
        case .unreachable: .unreachable
        // A Keychain that cannot be read is no sign-out: it reads as an
        // answer not understood, and can be tried again.
        case .invalidResponse, .sessionUnreadable: .invalidResponse
        }
    }

    /// The Needs you item's words of a failed payment: the amount, the plan,
    /// the day it was declined and the day to update the payment method by.
    static func paymentFailedBody(
        _ due: SubscriptionPaymentDue, plans: [SubscriptionPlanDetails], clock: SubscriptionClock
    ) -> String {
        "\(money(due, clock: clock)) for \(plans.name(for: due.plan)) was declined on "
            + "\(date(due.declinedOn, clock: clock)). "
            + "Update your payment method by \(date(due.payBy, clock: clock)). \(SubscriptionCopy.keepsWorking.text)"
    }
}
