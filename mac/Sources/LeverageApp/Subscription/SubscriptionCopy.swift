import Foundation
import LeverageKit

/// The owner-facing words of Leverage's own subscription: the account row's
/// second line, the menu's plan, the Needs you item of a failed payment, and
/// the Subscription page and its sheets (FR-001, FR-002, FR-007 to FR-018).
/// They always say "subscription", never "account" (FR-025).
///
/// What each plan includes is ADR 0023's decision; its wording on the cards
/// is a placeholder for the owner to write (`planSupport`).
enum SubscriptionCopy: OwnerFacingCopy {
    case noSubscription, cardDeclined
    case chip, paymentFailedHeading, keepsWorking
    case updatePaymentMethod, openSubscription
    // The plans (FR-007)
    case choosePlanHeading, choosePlanNote, aMonth, wholeApp, support, payWith
    case starterSupport, plusSupport, proSupport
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
    case bannerHeading
    // Failures
    case notSetUp, stripeFailed, unreachable, signedOut, alreadySubscribed, nothingToManage, invalidResponse
    case browserFailed, tryAgain, opening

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
        case .wholeApp: "Everything in Leverage"
        case .support: "Support"
        case .payWith: "Pay with Apple Pay, Link or a card, through Stripe."
        // Placeholders for the owner to write (ADR 0023, "Plans").
        case .starterSupport: "Community support through GitHub"
        case .plusSupport: "Private email support, answered within three business days"
        case .proSupport: "Private email support, answered within one business day"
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
        case .changePlanNote: "The difference in price is added to or taken off your next payment."
        case .yourPlan: "Your plan"
        case .bannerHeading: "Your subscription payment didn't go through."
        case .notSetUp: "Subscriptions aren't available yet. Everything in Leverage keeps working without one."
        case .stripeFailed: "Stripe could not be reached. Try again."
        case .unreachable: "The subscription service could not be reached. Check your connection and try again."
        case .signedOut: "Sign in to Leverage again to manage your subscription."
        case .alreadySubscribed: "You already have a subscription. Change the plan instead."
        case .nothingToManage: "There is no subscription to manage yet."
        case .invalidResponse: "The subscription service gave an answer Leverage doesn't understand. Try again later."
        case .browserFailed: "Your browser could not be opened. Try again."
        case .tryAgain: "Try again"
        case .opening: "Opening Stripe…"
        }
    }

    /// The plans in the order the page shows them (FR-007).
    static let planOrder: [SubscriptionPlan] = [.pro, .starter, .plus]

    /// The plan with its price, as the menu's header shows it: "Plus, $20 a month".
    static func planWithPrice(_ plan: SubscriptionPlan) -> String {
        "\(plan.name), $\(plan.monthlyDollars) a month"
    }

    /// The plan's price alone: "$20".
    static func price(_ plan: SubscriptionPlan) -> String { "$\(plan.monthlyDollars)" }

    /// The support a plan includes (ADR 0023); the wording is a placeholder.
    static func planSupport(_ plan: SubscriptionPlan) -> SubscriptionCopy {
        switch plan {
        case .starter: .starterSupport
        case .plus: .plusSupport
        case .pro: .proSupport
        }
    }

    static func choose(_ plan: SubscriptionPlan) -> String { "Choose \(plan.name)" }

    static func subscribeTitle(_ plan: SubscriptionPlan) -> String { "Subscribe to \(plan.name)" }

    /// "$20 a month, starting today. Cancel at any time." (FR-008)
    static func startingToday(_ plan: SubscriptionPlan) -> String {
        "\(price(plan)) a month, starting today. Cancel at any time."
    }

    /// What the waiting sheet says while Checkout is open (FR-010).
    static func waitingBody(_ plan: SubscriptionPlan) -> String {
        "Stripe's checkout for \(planWithPrice(plan)), is open in your browser. "
            + "This window updates by itself when the payment goes through."
    }

    static func youreOn(_ plan: SubscriptionPlan) -> String { "You're on \(plan.name)" }

    /// What the paid sheet says: the price and the next payment's date (FR-010).
    static func subscribedBody(
        _ plan: SubscriptionPlan, renewsOn: Date?, email: String?, clock: SubscriptionClock
    ) -> String {
        var text = "\(price(plan)) a month."
        if let renewsOn { text += " Your next payment is on \(date(renewsOn, clock: clock))." }
        if let email { text += " A receipt is on its way to \(email)." }
        return text
    }

    /// An amount of US cents, as "$20.00".
    static func money(cents: Int, clock: SubscriptionClock) -> String {
        money(cents: cents, currency: "usd", clock: clock)
    }

    /// An amount in cents of a lowercase ISO currency, as Stripe reports it.
    static func money(cents: Int, currency: String, clock: SubscriptionClock) -> String {
        (Decimal(cents) / 100).formatted(.currency(code: currency.uppercased()).locale(clock.locale))
    }

    static func date(_ date: Date, clock: SubscriptionClock) -> String {
        let style = Date.FormatStyle(
            date: .long, time: .omitted, locale: clock.locale, calendar: clock.calendar,
            timeZone: clock.calendar.timeZone)
        return date.formatted(style)
    }

    /// "$21.63 on January 15, 2027": the amount Stripe will charge, with tax,
    /// proration and credit, when the service reports it in US dollars;
    /// otherwise the plan's price.
    static func nextPaymentLine(
        _ plan: SubscriptionPlan, payment: SubscriptionNextPayment?, on day: Date, clock: SubscriptionClock
    ) -> String {
        let cents = payment.flatMap { $0.currency.lowercased() == "usd" ? $0.amountCents : nil }
            ?? plan.monthlyDollars * 100
        return "\(money(cents: cents, clock: clock)) on \(date(day, clock: clock))"
    }

    /// A receipt's amount and plan: "$20.00, Plus", or the amount alone when
    /// its price is not one of the plans.
    static func receiptAmount(_ receipt: SubscriptionReceipt, clock: SubscriptionClock) -> String {
        let amount = money(cents: receipt.amountCents, currency: receipt.currency, clock: clock)
        return receipt.plan.map { "\(amount), \($0.name)" } ?? amount
    }

    /// "$20.00, declined on December 15, 2026"
    static func paymentDueLine(_ due: SubscriptionPaymentDue, clock: SubscriptionClock) -> String {
        "\(money(cents: due.amountCents, clock: clock)), declined on \(date(due.declinedOn, clock: clock))"
    }

    static func declinedOn(_ day: Date, clock: SubscriptionClock) -> String {
        "Declined on \(date(day, clock: clock))"
    }

    /// "January 15, 2027. No further payment is taken."
    static func endsLine(_ day: Date, clock: SubscriptionClock) -> String {
        "\(date(day, clock: clock)). No further payment is taken."
    }

    /// "Everything in Leverage, and private email support, answered within …"
    static func includesLine(_ plan: SubscriptionPlan) -> String {
        let support = planSupport(plan).text
        return "\(wholeApp.text), and \(support.prefix(1).lowercased())\(support.dropFirst())"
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
        case .nothingToManage: .nothingToManage
        case .unreachable: .unreachable
        case .invalidResponse: .invalidResponse
        }
    }

    /// The Needs you item's words of a failed payment: the amount, the plan,
    /// the day it was declined and the day to update the payment method by.
    static func paymentFailedBody(_ due: SubscriptionPaymentDue, clock: SubscriptionClock) -> String {
        "\(money(cents: due.amountCents, clock: clock)) for \(due.plan.name) was declined on "
            + "\(date(due.declinedOn, clock: clock)). "
            + "Update your payment method by \(date(due.payBy, clock: clock)). \(SubscriptionCopy.keepsWorking.text)"
    }
}
