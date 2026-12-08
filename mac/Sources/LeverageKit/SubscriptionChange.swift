import Foundation

/// Extra information for a client that understands reviewed billing changes.
/// The four original subscription states stay readable by released clients.
public struct SubscriptionManagement: Codable, Equatable, Sendable {
    public let condition: String
    public let date: Date?
    public let endsOn: Date?
    public let grantFundedPlan: SubscriptionPlan?
    public let grantEndsAt: Date?
    public let amountCents: Int?
    public let currency: String?
    public let interval: String?
    public let intervalCount: Int?
    enum CodingKeys: String, CodingKey {
        case condition, date, currency, interval
        case endsOn = "ends_on", grantFundedPlan = "grant_funded_plan", grantEndsAt = "grant_ends_at"
        case amountCents = "amount_cents", intervalCount = "interval_count"
    }
}

public enum SubscriptionChangeOperation: String, Codable, Sendable {
    case resume, change, cancel
    case switchPlan = "switch"
    case returnToPaid = "return_to_paid"
}

public struct SubscriptionChangeReview: Decodable, Equatable, Sendable {
    public let token: String
    public let action: SubscriptionChangeOperation
    public let plan: SubscriptionPlan
    public let amountCents: Int
    public let currency: String
    public let interval: String
    public let intervalCount: Int
    public let adjustmentCents: Int
    public let effectiveAt: Date
    public let periodEndsAt: Date
    public let restartsRenewal: Bool
    public let equivalentArchivedPrice: Bool?
    public let wasEnding: Bool?
    /// The service charges `adjustmentCents` to the payment method as soon as
    /// the change is confirmed (an upgrade, ADR 0053). Older services omit it,
    /// which reads as false: the adjustment is applied on the next payment.
    public let chargedNow: Bool?
    enum CodingKeys: String, CodingKey {
        case action, plan, token, currency, interval
        case chargedNow = "charged_now"
        case intervalCount = "interval_count", amountCents = "amount_cents", adjustmentCents = "adjustment_cents"
        case equivalentArchivedPrice = "equivalent_archived_price"
        case wasEnding = "was_ending"
        case effectiveAt = "effective_at", periodEndsAt = "period_ends_at", restartsRenewal = "restarts_renewal"
    }
}

public struct SubscriptionSettlement: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let revokedOn: Date
    public let amountCents: Int
    public let amountVerified: Bool?
    public let cashCents: Int
    public let balanceCents: Int
    public let adjustmentCents: Int?
    public let currency: String
    public let status: String
    public let destination: String
    public let invoiceID: String?
    enum CodingKeys: String, CodingKey {
        case id, currency, status, destination
        case amountVerified = "amount_verified"
        case revokedOn = "revoked_on", amountCents = "amount_cents", cashCents = "cash_cents"
        case balanceCents = "balance_cents", adjustmentCents = "adjustment_cents", invoiceID = "invoice_id"
    }
}

public struct SubscriptionBillingHistory: Sendable {
    public let receipts: [SubscriptionReceipt]
    public let settlements: [SubscriptionSettlement]

    public init(receipts: [SubscriptionReceipt], settlements: [SubscriptionSettlement]) {
        self.receipts = receipts
        self.settlements = settlements
    }
}
