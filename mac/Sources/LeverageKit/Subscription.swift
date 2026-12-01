import Foundation

/// One of the three plans of Leverage's own subscription (FR-007, ADR 0023).
/// The raw value is the plan key the subscription service uses.
public enum SubscriptionPlan: String, Codable, CaseIterable, Sendable {
    case starter, plus, pro

    /// The plan's name as the owner reads it.
    public var name: String {
        switch self {
        case .starter: "Starter"
        case .plus: "Plus"
        case .pro: "Pro"
        }
    }

    /// The price of a month, in US dollars.
    public var monthlyDollars: Int {
        switch self {
        case .starter: 7
        case .plus: 20
        case .pro: 100
        }
    }
}

/// A subscription payment that did not go through (FR-017, FR-018): the
/// plan it was for, the amount in US cents, the day it was declined, and the
/// day by which the owner can update the payment method.
public struct SubscriptionPaymentDue: Codable, Equatable, Sendable {
    public let plan: SubscriptionPlan
    public let amountCents: Int
    public let declinedOn: Date
    public let payBy: Date

    public init(plan: SubscriptionPlan, amountCents: Int, declinedOn: Date, payBy: Date) {
        self.plan = plan
        self.amountCents = amountCents
        self.declinedOn = declinedOn
        self.payBy = payBy
    }

    enum CodingKeys: String, CodingKey {
        case plan
        case amountCents = "amount_cents"
        case declinedOn = "declined_on"
        case payBy = "pay_by"
    }
}

/// The owner's subscription as this Mac last learned it (FR-023): no
/// subscription, active, a payment due, or cancelled at a date. It is kept
/// outside the event log, and no event payload carries any of it.
public enum SubscriptionState: Equatable, Sendable {
    case none
    case active(plan: SubscriptionPlan, renewsOn: Date)
    case paymentDue(SubscriptionPaymentDue)
    case cancelled(plan: SubscriptionPlan, endsOn: Date)

    /// The plan the state names; nil with no subscription.
    public var plan: SubscriptionPlan? {
        switch self {
        case .none: nil
        case .active(let plan, _), .cancelled(let plan, _): plan
        case .paymentDue(let due): due.plan
        }
    }
}

extension SubscriptionState: Codable {
    private enum Status: String, Codable { case none, active, paymentDue = "payment_due", cancelled }

    private enum CodingKeys: String, CodingKey {
        case status, plan
        case renewsOn = "renews_on"
        case endsOn = "ends_on"
        case paymentDue = "payment_due"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Status.self, forKey: .status) {
        case .none: self = .none
        case .active:
            self = .active(
                plan: try container.decode(SubscriptionPlan.self, forKey: .plan),
                renewsOn: try container.decode(Date.self, forKey: .renewsOn))
        case .paymentDue:
            self = .paymentDue(try container.decode(SubscriptionPaymentDue.self, forKey: .paymentDue))
        case .cancelled:
            self = .cancelled(
                plan: try container.decode(SubscriptionPlan.self, forKey: .plan),
                endsOn: try container.decode(Date.self, forKey: .endsOn))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            try container.encode(Status.none, forKey: .status)
        case .active(let plan, let renewsOn):
            try container.encode(Status.active, forKey: .status)
            try container.encode(plan, forKey: .plan)
            try container.encode(renewsOn, forKey: .renewsOn)
        case .paymentDue(let due):
            try container.encode(Status.paymentDue, forKey: .status)
            try container.encode(due, forKey: .paymentDue)
        case .cancelled(let plan, let endsOn):
            try container.encode(Status.cancelled, forKey: .status)
            try container.encode(plan, forKey: .plan)
            try container.encode(endsOn, forKey: .endsOn)
        }
    }
}

extension JSONEncoder {
    /// How the subscription's state is written on this Mac: ISO 8601 dates,
    /// sorted keys.
    public static var subscription: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    /// Reads what `JSONEncoder.subscription` writes.
    public static var subscription: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Keeps the subscription's state on this Mac, outside the event log, so the
/// account row and Needs you can show it before the service answers (FR-023).
public protocol SubscriptionStoring: AnyObject, Sendable {
    /// The stored state; `.none` when none was stored or it cannot be read.
    func load() -> SubscriptionState
    func save(_ state: SubscriptionState) throws
}

/// Answers "what is this owner's subscription?" (FR-021). The real client
/// reaches the subscription service at the account host (ADR 0023).
public protocol SubscriptionServiceClient: Sendable {
    func subscription() async throws -> SubscriptionState
}

/// The client until the subscription service exists: there is no
/// subscription.
public struct NoSubscriptionService: SubscriptionServiceClient {
    public init() {}

    public func subscription() async throws -> SubscriptionState { .none }
}

/// A subscription state kept in memory: gone when the app quits.
public final class InMemorySubscriptionStore: SubscriptionStoring, @unchecked Sendable {
    public static let shared = InMemorySubscriptionStore()

    private let lock = NSLock()
    private var stored = SubscriptionState.none

    public init() {}

    public func load() -> SubscriptionState { lock.withLock { stored } }
    public func save(_ state: SubscriptionState) throws { lock.withLock { stored = state } }
}
