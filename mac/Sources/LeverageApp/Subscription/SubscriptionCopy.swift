import Foundation
import LeverageKit

/// The owner-facing words of Leverage's own subscription: the account row's
/// second line, the menu's plan, and the Needs you item of a failed payment
/// (FR-001, FR-002, FR-017, FR-018). They always say "subscription", never
/// "account" (FR-025).
enum SubscriptionCopy: OwnerFacingCopy {
    case noSubscription, cardDeclined
    case chip, paymentFailedHeading, keepsWorking
    case updatePaymentMethod, openSubscription

    var text: String {
        switch self {
        case .noSubscription: "No subscription"
        case .cardDeclined: "Card declined"
        case .chip: "Subscription"
        case .paymentFailedHeading: "Your subscription payment didn't go through"
        case .keepsWorking: "Until then, everything keeps working."
        case .updatePaymentMethod: "Update payment method"
        case .openSubscription: "Open Subscription"
        }
    }

    /// The plan with its price, as the menu's header shows it: "Plus, $20 a month".
    static func planWithPrice(_ plan: SubscriptionPlan) -> String {
        "\(plan.name), $\(plan.monthlyDollars) a month"
    }

    /// What the Needs you item says of a failed payment: the amount, the plan,
    /// the day it was declined and the day to update the payment method by.
    static func paymentFailedBody(_ due: SubscriptionPaymentDue, clock: SubscriptionClock) -> String {
        let amount = (Decimal(due.amountCents) / 100).formatted(.currency(code: "USD").locale(clock.locale))
        let style = Date.FormatStyle(
            date: .long, time: .omitted, locale: clock.locale, calendar: clock.calendar,
            timeZone: clock.calendar.timeZone)
        return "\(amount) for \(due.plan.name) was declined on \(due.declinedOn.formatted(style)). "
            + "Update your payment method by \(due.payBy.formatted(style)). \(SubscriptionCopy.keepsWorking.text)"
    }
}
