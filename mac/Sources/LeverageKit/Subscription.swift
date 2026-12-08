import Foundation

/// A plan of Leverage's own subscription (FR-007, ADR 0023), named by the key
/// the subscription service uses ("starter", "plus", "pro", or one the
/// service added since). It is written as that bare string, so a stored
/// subscription and the service's answers read the same as before. What the
/// plan is called, costs and includes comes from the service's plan list
/// (`SubscriptionPlanDetails`), never from the app.
public struct SubscriptionPlan: Hashable, Codable, Sendable {
    public let key: String

    public init(key: String) { self.key = key }

    public init(from decoder: any Decoder) throws {
        key = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(key)
    }
}

/// One plan as the subscription service lists it (`GET /subscription/plans`):
/// its name, the price of one period in the currency's minor unit, what it
/// includes and its support line. A retired plan (`offered` false) is still
/// listed, so an existing subscriber's plan can be named, but it is not
/// shown as a card and Checkout does not take it. Its feature settings and
/// the service's lines for them (FR-191) are empty in an answer from before
/// plan features. Fields the app does not know are ignored.
public struct SubscriptionPlanDetails: Codable, Equatable, Identifiable, Sendable {
    public let key: String
    public let name: String
    public let amountCents: Int
    /// The catalog's number of minor units in one major unit (1 or 100).
    public let minorUnitsPerMajor: Int
    /// A lowercase ISO 4217 code, as the service writes it.
    public let currency: String
    /// Only "month" so far.
    public let interval: String
    public let includes: [String]
    public let support: String
    public let offered: Bool
    /// What the plan unlocks (FR-189); a feature left out is on and unlimited.
    public let features: PlanFeatureSettings
    /// The service's words for the features that are on, in the list's order.
    public let featureLines: [String]

    public var id: String { key }
    public var plan: SubscriptionPlan { SubscriptionPlan(key: key) }
    public var majorAmount: Decimal { Decimal(amountCents) / Decimal(minorUnitsPerMajor) }
    /// What a plan card and the Subscription page list: the feature lines,
    /// then the plan's own lines (FR-191).
    public var cardLines: [String] { featureLines + includes }

    public init(
        key: String, name: String, amountCents: Int, currency: String = "usd", minorUnitsPerMajor: Int? = nil,
        interval: String = "month",
        includes: [String] = [], support: String = "", offered: Bool = true,
        features: PlanFeatureSettings = PlanFeatureSettings(), featureLines: [String] = []
    ) {
        self.key = key
        self.name = name
        self.amountCents = amountCents
        self.currency = currency
        self.minorUnitsPerMajor = Self.resolvedMinorUnitsPerMajor(minorUnitsPerMajor, currency: currency)
        self.interval = interval
        self.includes = includes
        self.support = support
        self.offered = offered
        self.features = features
        self.featureLines = featureLines
    }

    enum CodingKeys: String, CodingKey {
        case key, name, currency, interval, includes, support, offered, features
        case amountCents = "amount_cents"
        case minorUnitsPerMajor = "minor_units_per_major"
        case featureLines = "feature_lines"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        name = try container.decode(String.self, forKey: .name)
        amountCents = try container.decode(Int.self, forKey: .amountCents)
        currency = try container.decode(String.self, forKey: .currency)
        let scale = try? container.decodeIfPresent(Int.self, forKey: .minorUnitsPerMajor)
        minorUnitsPerMajor = Self.resolvedMinorUnitsPerMajor(scale, currency: currency)
        interval = try container.decode(String.self, forKey: .interval)
        includes = try container.decodeIfPresent([String].self, forKey: .includes) ?? []
        support = try container.decodeIfPresent(String.self, forKey: .support) ?? ""
        offered = try container.decodeIfPresent(Bool.self, forKey: .offered) ?? true
        features = (try? container.decodeIfPresent(PlanFeatureSettings.self, forKey: .features)) ?? PlanFeatureSettings()
        featureLines = (try? container.decodeIfPresent([String].self, forKey: .featureLines)) ?? []
    }

    public static func resolvedMinorUnitsPerMajor(_ units: Int?, currency: String) -> Int {
        if let units, units == 1 || units == 100 { return units }
        return planWholeCurrencies.contains(currency.lowercased()) ? 1 : 100
    }

    /// The currencies a plan's amount counts whole: the account service's
    /// `Plan::ZERO_DECIMAL`, which a test compares, and what every service
    /// showed for a list that does not name its units.
    public static let planWholeCurrencies: Set<String> = [
        "bif", "clp", "djf", "gnf", "jpy", "kmf", "krw", "mga", "pyg", "rwf", "ugx", "vnd", "vuv", "xaf", "xof", "xpf",
    ]
}

/// The units of Stripe's API amounts (docs.stripe.com/currencies): a
/// zero-decimal currency's amount is in major units, every other
/// currency's in hundredths. ISK and UGX are two-decimal in the API, so
/// 5 UGX is 500. The list is the account service's `Plan::ZERO_DECIMAL`
/// less `Plan::STRIPE_HUNDREDTHS`, which a test compares. Every amount
/// Stripe reports (receipts, previews, declined payments) is scaled by
/// this; a plan list's units apply only to that list's plan prices.
public enum StripeAmountUnits {
    public static let zeroDecimalCurrencies: Set<String> = SubscriptionPlanDetails.planWholeCurrencies.subtracting(["ugx"])

    /// 1 for a zero-decimal currency, otherwise 100.
    public static func minorUnitsPerMajor(_ currency: String) -> Int {
        zeroDecimalCurrencies.contains(currency.lowercased()) ? 1 : 100
    }
}

extension Array where Element == SubscriptionPlanDetails {
    /// The plans that can be chosen, in the service's order.
    public var offered: [SubscriptionPlanDetails] { filter(\.offered) }

    /// The listed plan with this key, retired or not.
    public func details(for plan: SubscriptionPlan) -> SubscriptionPlanDetails? {
        first { $0.key == plan.key }
    }

    /// The plan's name from the list, or its key with a capital when the
    /// list does not have it.
    public func name(for plan: SubscriptionPlan) -> String {
        details(for: plan)?.name ?? (plan.key.prefix(1).uppercased() + plan.key.dropFirst())
    }
}

/// Keeps the last plan list the service answered with on this Mac, beside the
/// subscription's state and outside the event log, so the plans show before
/// the next read and when it fails.
public protocol SubscriptionPlansStoring: AnyObject, Sendable {
    /// The stored list; nil when none was stored or it cannot be read.
    func load() -> SubscriptionPlanList?
    func save(_ plans: SubscriptionPlanList) throws
}

/// A plan list kept in memory: gone when the app quits.
public final class InMemorySubscriptionPlansStore: SubscriptionPlansStoring, @unchecked Sendable {
    public static let shared = InMemorySubscriptionPlansStore()

    private let lock = NSLock()
    private var stored: SubscriptionPlanList?

    public init() {}

    public func load() -> SubscriptionPlanList? { lock.withLock { stored } }
    public func save(_ plans: SubscriptionPlanList) throws { lock.withLock { stored = plans } }
}

/// A subscription payment that did not go through (FR-017, FR-018): the
/// plan it was for, the amount in the minor unit of its currency (US cents
/// when the service names none), the day it was declined, the
/// day by which the owner can update the payment method and, when the
/// service reports it, the end of the period already paid for: the day the
/// subscription ends if it is cancelled now (FR-015).
public struct SubscriptionPaymentDue: Codable, Equatable, Sendable {
    public let plan: SubscriptionPlan
    public let amountCents: Int
    /// A lowercase ISO 4217 code, as Stripe sends it; nil from a service
    /// that does not name it, which is read as US dollars.
    public let currency: String?
    public let declinedOn: Date
    public let payBy: Date
    public let periodEndsOn: Date?
    /// The service's id of the invoice that was not paid; nil from a
    /// service, or in a file, written before the service named it.
    public let invoiceID: String?

    public init(
        plan: SubscriptionPlan, amountCents: Int, currency: String? = nil, declinedOn: Date, payBy: Date,
        periodEndsOn: Date? = nil, invoiceID: String? = nil
    ) {
        self.invoiceID = invoiceID
        self.plan = plan
        self.amountCents = amountCents
        self.currency = currency
        self.declinedOn = declinedOn
        self.payBy = payBy
        self.periodEndsOn = periodEndsOn
    }

    enum CodingKeys: String, CodingKey {
        case plan
        case amountCents = "amount_cents"
        case currency
        case declinedOn = "declined_on"
        case payBy = "pay_by"
        case periodEndsOn = "period_ends_on"
        case invoiceID = "invoice_id"
    }

    /// Whether `other` is this same failed payment: the one question every
    /// part asks before it gives a payment the owner's notes on it or holds
    /// back its announcement.
    ///
    /// The subscription service names the invoice (`invoice_id`). When
    /// both payments carry one, the ids alone answer: two invoices that
    /// agree in everything else are two payments, and one invoice whose
    /// dates moved is one.
    ///
    /// A payment kept before the service named the invoice, or answered
    /// by a service that does not, has no id. Then a failed payment is
    /// known by what the service says of it and
    /// does not revise: its plan, its amount and its currency, where a
    /// payment kept before the service named the currency is in US
    /// dollars. Two payments declined at the same moment that differ in
    /// any of these are two payments.
    ///
    /// The service can move one invoice's first failure earlier, and its
    /// deadline with it, when an earlier attempt is delivered late. So two
    /// answers that agree in the rest are the same payment when their
    /// dates are equal, or when each allows the same time to pay and each
    /// was declined before the other's deadline. The period's end is not
    /// compared: it is the subscription's, not the invoice's.
    public func isSamePayment(as other: SubscriptionPaymentDue) -> Bool {
        if let invoiceID, let theirs = other.invoiceID { return invoiceID == theirs }
        guard plan == other.plan, amountCents == other.amountCents,
              (currency ?? Self.unnamedCurrency) == (other.currency ?? Self.unnamedCurrency) else { return false }
        if declinedOn == other.declinedOn, payBy == other.payBy { return true }
        return payBy.timeIntervalSince(declinedOn) == other.payBy.timeIntervalSince(other.declinedOn)
            && declinedOn < other.payBy && other.declinedOn < payBy
    }

    /// The currency of a payment whose service did not name one.
    private static let unnamedCurrency = "usd"
}

/// What Stripe will charge at an active subscription's next renewal
/// (FR-012): its upcoming invoice's amount due, with tax, proration and
/// credit included, in cents of a lowercase ISO currency.
public struct SubscriptionNextPayment: Codable, Equatable, Sendable {
    public let amountCents: Int
    public let currency: String

    public init(amountCents: Int, currency: String) {
        self.amountCents = amountCents
        self.currency = currency
    }

    enum CodingKeys: String, CodingKey {
        case amountCents = "amount_cents"
        case currency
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

/// What Stripe reports about the payment method the subscription is paid
/// with (FR-016): its kind and, for a card, its brand, last four digits and
/// expiry date. Never a card number or a security code: a `last4` that is
/// not exactly four digits is dropped.
public struct SubscriptionPaymentMethod: Equatable, Sendable {
    /// The kind Stripe reports. Apple Pay and Link can be cards in a wallet
    /// to Stripe, and then carry the card's brand and last four digits too.
    public enum Kind: Equatable, Sendable {
        case card, applePay, link
        /// Another Stripe payment method type, by its Stripe name.
        case other(String)

        public init(stripeName: String) {
            switch stripeName {
            case "card": self = .card
            case "apple_pay": self = .applePay
            case "link": self = .link
            default: self = .other(stripeName)
            }
        }

        public var stripeName: String {
            switch self {
            case .card: "card"
            case .applePay: "apple_pay"
            case .link: "link"
            case .other(let name): name
            }
        }
    }

    public let kind: Kind
    public let brand: String?
    public let last4: String?
    public let expMonth: Int?
    public let expYear: Int?

    public init(kind: Kind, brand: String? = nil, last4: String? = nil, expMonth: Int? = nil, expYear: Int? = nil) {
        self.kind = kind
        self.brand = brand
        self.last4 = last4.flatMap(Self.lastFour)
        self.expMonth = expMonth
        self.expYear = expYear
    }

    /// `text` when it is exactly four ASCII digits; nothing else is kept.
    private static func lastFour(_ text: String) -> String? {
        text.utf8.count == 4 && text.utf8.allSatisfy { (48...57).contains($0) } ? text : nil
    }
}

extension SubscriptionPaymentMethod: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, brand, last4
        case expMonth = "exp_month"
        case expYear = "exp_year"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            kind: Kind(stripeName: try container.decode(String.self, forKey: .kind)),
            brand: try container.decodeIfPresent(String.self, forKey: .brand),
            last4: try container.decodeIfPresent(String.self, forKey: .last4),
            expMonth: try container.decodeIfPresent(Int.self, forKey: .expMonth),
            expYear: try container.decodeIfPresent(Int.self, forKey: .expYear))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind.stripeName, forKey: .kind)
        try container.encodeIfPresent(brand, forKey: .brand)
        try container.encodeIfPresent(last4, forKey: .last4)
        try container.encodeIfPresent(expMonth, forKey: .expMonth)
        try container.encodeIfPresent(expYear, forKey: .expYear)
    }
}

/// The subscription as the service last reported it, as this Mac keeps it
/// (FR-023): its state and, when Stripe reports them, the payment method
/// summary of FR-016 and the next payment's amount (FR-012). Written flat,
/// in the service's own shape: the state's keys, and `payment_method` and
/// `next_payment` beside them.
public struct SubscriptionSnapshot: Equatable, Sendable {
    public var state: SubscriptionState
    public var paymentMethod: SubscriptionPaymentMethod?
    public var localNotes: [InboxNote] = []
    public var nextPayment: SubscriptionNextPayment?
    public var management: SubscriptionManagement?

    public init(
        _ state: SubscriptionState, paymentMethod: SubscriptionPaymentMethod? = nil,
        nextPayment: SubscriptionNextPayment? = nil
    ) {
        self.state = state
        self.paymentMethod = paymentMethod
        self.nextPayment = nextPayment
    }

    /// No subscription and no payment method.
    public static let none = SubscriptionSnapshot(.none)

    /// This snapshot with the owner's notes (FR-140) that `kept` holds on
    /// the same failed payment (`SubscriptionPaymentDue.isSamePayment`) and
    /// this one lacks: `kept`'s notes first, then this one's others, each
    /// once, by note id. Any other snapshot is answered as it is.
    public func withNotes(keptIn kept: SubscriptionSnapshot?) -> SubscriptionSnapshot {
        guard let kept, case .paymentDue(let due) = state, case .paymentDue(let earlier) = kept.state,
              earlier.isSamePayment(as: due), !kept.localNotes.isEmpty else { return self }
        let keptIDs = Set(kept.localNotes.map(\.id))
        var merged = self
        merged.localNotes = kept.localNotes + localNotes.filter { !keptIDs.contains($0.id) }
        return merged
    }
}

extension SubscriptionSnapshot: Codable {
    private enum CodingKeys: String, CodingKey {
        case management
        case paymentMethod = "payment_method"
        case nextPayment = "next_payment"
        case localNotes = "local_notes"
    }

    /// A payment method or next payment that cannot be read is left out;
    /// the state still is.
    public init(from decoder: any Decoder) throws {
        state = try SubscriptionState(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        management = try container.decodeIfPresent(SubscriptionManagement.self, forKey: .management)
        paymentMethod = (try? container.decodeIfPresent(SubscriptionPaymentMethod.self, forKey: .paymentMethod)) ?? nil
        localNotes = try container.decodeIfPresent([InboxNote].self, forKey: .localNotes) ?? []
        nextPayment = (try? container.decodeIfPresent(SubscriptionNextPayment.self, forKey: .nextPayment)) ?? nil
    }

    public func encode(to encoder: any Encoder) throws {
        try state.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(management, forKey: .management)
        try container.encodeIfPresent(paymentMethod, forKey: .paymentMethod)
        try container.encodeIfPresent(nextPayment, forKey: .nextPayment)
        if !localNotes.isEmpty { try container.encode(localNotes, forKey: .localNotes) }
    }
}

/// A paid invoice of the owner's subscription, as the receipts list shows
/// it (FR-012): the day it was paid, the amount in cents of a lowercase ISO
/// currency, the plan when its price is one of the three, and Stripe's page
/// for it, which View opens (FR-013). Receipts are read when the page asks
/// and kept in memory only, never on this Mac's disk (ADR 0023); their URLs
/// are never logged.
public struct SubscriptionReceipt: Equatable, Identifiable, Sendable {
    public let id: String
    public let paidOn: Date
    public let amountCents: Int
    public let currency: String
    public let plan: SubscriptionPlan?
    public let url: URL
    public let pdfURL: URL?

    public init(
        id: String, paidOn: Date, amountCents: Int, currency: String, plan: SubscriptionPlan?, url: URL,
        pdfURL: URL? = nil
    ) {
        self.id = id
        self.paidOn = paidOn
        self.amountCents = amountCents
        self.currency = currency
        self.plan = plan
        self.url = url
        self.pdfURL = pdfURL
    }
}

/// Keeps the subscription's state on this Mac, outside the event log, so the
/// account row and Needs you can show it before the service answers (FR-023).
/// Each snapshot belongs to the hosted account it was read for, and is given
/// back only for that account: signing out, or another account signing in,
/// hides it without deleting it.
public protocol SubscriptionStoring: AnyObject, Sendable {
    /// The snapshot kept for `account`; nil when this Mac has not yet heard
    /// from the subscription service for it, or what it kept cannot be read:
    /// the subscription is then unknown, not No subscription.
    func kept(account: UUID) -> SubscriptionSnapshot?
    /// Keeps `snapshot` for `account`, leaving every other account's, and
    /// answers what it kept: `snapshot` with the notes already kept for
    /// `account` on the same failed payment, read and written as one step
    /// (`SubscriptionSnapshot.withNotes(keptIn:)`), so that no note is lost
    /// when the caller could not read them; and what the account's history
    /// says of that failed payment, read in the same step, so that a failed
    /// payment is announced once (FR-018).
    func keep(_ snapshot: SubscriptionSnapshot, account: UUID) throws -> SubscriptionKept
    /// The failed payment kept for `account` while its history could not be
    /// read, so that whether it is new is still undecided; nil when there
    /// is none. A later `keep` of that payment, a note's included, decides
    /// it once the history can be read.
    func undecidedPayment(account: UUID) -> SubscriptionPaymentDue?
    /// What is kept for `account`, its snapshot and its undecided failed
    /// payment, from one read: either both are read or the subscription
    /// is unknown (nil), never a snapshot whose question was lost.
    func held(account: UUID) -> SubscriptionHeld?
}

/// What a store keeps for one account, as one read of it answered.
public struct SubscriptionHeld: Equatable, Sendable {
    public var snapshot: SubscriptionSnapshot
    /// The failed payment whose announcement is still undecided.
    public var undecided: SubscriptionPaymentDue?

    public init(snapshot: SubscriptionSnapshot, undecided: SubscriptionPaymentDue? = nil) {
        self.snapshot = snapshot
        self.undecided = undecided
    }
}

/// What an account's history says of the failed payment being kept.
public enum PaymentNews: Equatable, Sendable {
    /// The account already held this failed payment, or the snapshot holds
    /// none: there is nothing to announce.
    case known
    /// The history was read and does not hold it: it is announced, once.
    case new
    /// The history cannot be read now, so it is not announced: the store
    /// keeps the question (`undecidedPayment`), and a later `keep` that can
    /// read the history answers `known` or, once, `new`.
    case unknown
}

/// What `SubscriptionStoring.keep` kept, and what the account's history
/// says of its failed payment.
public struct SubscriptionKept: Equatable, Sendable {
    public let snapshot: SubscriptionSnapshot
    public let news: PaymentNews
    /// The failed payment kept came back from the account's earlier
    /// payments, where it went with its announcement undecided: it is
    /// known here, and whether it was ever announced is still to be asked.
    public let undecided: Bool

    public init(snapshot: SubscriptionSnapshot, news: PaymentNews, undecided: Bool = false) {
        self.snapshot = snapshot
        self.news = news
        self.undecided = undecided
    }

    /// `snapshot` kept over `previous`, what was kept for the same account
    /// and is all of its history.
    public static func keeping(_ snapshot: SubscriptionSnapshot, over previous: SubscriptionSnapshot?) -> SubscriptionKept {
        SubscriptionKept(snapshot: snapshot.withNotes(keptIn: previous), news: snapshot.holdsPayment(of: previous) ? .known : .new)
    }

    /// `snapshot` kept over `previous` for one account, with the failed
    /// payments that account held before (`earlier`). No note is dropped:
    /// the owner's notes exist on this Mac alone, so whatever replaces
    /// what is kept, a read, a plan change's answer or a cancel's, every
    /// note `previous` holds either stays in what is kept (the same
    /// failed payment) or moves to `earlier` with its payment, and comes
    /// back when that payment is kept again. A failed payment `earlier`
    /// holds was known on this Mac: it is not new.
    ///
    /// `question` is the failed payment `previous` holds whose
    /// announcement is undecided (`SubscriptionStoring.undecidedPayment`).
    /// The question goes where its payment goes: to `earlier` with it,
    /// and back with it (`undecided` of the answer), so that a payment
    /// never announced is not taken for an announced one because another
    /// state was kept in between.
    public static func keeping(
        _ snapshot: SubscriptionSnapshot, over previous: SubscriptionSnapshot?, earlier: inout [SubscriptionEarlierPayment],
        question: SubscriptionPaymentDue? = nil
    ) -> SubscriptionKept {
        var kept = snapshot.withNotes(keptIn: previous)
        var known = snapshot.holdsPayment(of: previous)
        if case .paymentDue(let held)? = previous?.state, !known || snapshot.paymentDue == nil {
            SubscriptionEarlierPayment.add(
                held, notes: previous?.localNotes ?? [], undecided: question.map(held.isSamePayment) == true, to: &earlier)
        }
        var undecided = false
        if let due = snapshot.paymentDue {
            for index in earlier.indices where earlier[index].payment.isSamePayment(as: due) {
                known = true
                undecided = undecided || earlier[index].undecided
                earlier[index].undecided = false
                earlier[index].bind(to: due)
                let have = Set(kept.localNotes.map(\.id))
                kept.localNotes = earlier[index].notes.filter { !have.contains($0.id) } + kept.localNotes
            }
            earlier.removeAll { $0.payment.isSamePayment(as: due) && !$0.notes.isEmpty }
            SubscriptionEarlierPayment.mergeBound(&earlier)
        }
        return SubscriptionKept(snapshot: kept, news: known ? .known : .new, undecided: undecided)
    }
}

/// A failed payment an account held before the one kept now, with the
/// notes the owner wrote on it, and whether its announcement was still
/// undecided when another state was kept over it.
public struct SubscriptionEarlierPayment: Codable, Equatable, Sendable {
    public var payment: SubscriptionPaymentDue
    public var notes: [InboxNote]
    public var undecided: Bool

    public init(payment: SubscriptionPaymentDue, notes: [InboxNote], undecided: Bool = false) {
        self.payment = payment
        self.notes = notes
        self.undecided = undecided
    }

    private enum CodingKeys: String, CodingKey { case payment, notes, undecided }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        payment = try container.decode(SubscriptionPaymentDue.self, forKey: .payment)
        notes = try container.decode([InboxNote].self, forKey: .notes)
        undecided = try container.decodeIfPresent(Bool.self, forKey: .undecided) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(payment, forKey: .payment)
        try container.encode(notes, forKey: .notes)
        if undecided { try container.encode(true, forKey: .undecided) }
    }

    /// How many payments with no note and no question are remembered,
    /// the latest ones; one with notes, or whose announcement is
    /// undecided, is never forgotten.
    static let remembered = 6

    private var isBare: Bool { notes.isEmpty && !undecided }

    /// An entry kept before the service named its invoice was matched to
    /// `payment` by the tolerant comparison. Once the service names that
    /// payment's invoice, the entry is that invoice's and no other's: it
    /// takes the payment as the service names it, so that another invoice
    /// with the same plan, amount and dates never matches it, nor the
    /// notes it holds.
    mutating func bind(to payment: SubscriptionPaymentDue) {
        if self.payment.invoiceID == nil, payment.invoiceID != nil { self.payment = payment }
    }

    /// Entries bound to one invoice are one entry: the first keeps the
    /// notes and the question of the others.
    static func mergeBound(_ earlier: inout [SubscriptionEarlierPayment]) {
        var first: [String: Int] = [:]
        var merged: [SubscriptionEarlierPayment] = []
        for entry in earlier {
            guard let id = entry.payment.invoiceID else { merged.append(entry); continue }
            if let index = first[id] {
                let have = Set(merged[index].notes.map(\.id))
                merged[index].notes += entry.notes.filter { !have.contains($0.id) }
                merged[index].undecided = merged[index].undecided || entry.undecided
            } else {
                first[id] = merged.count
                merged.append(entry)
            }
        }
        earlier = merged
    }

    static func add(
        _ payment: SubscriptionPaymentDue, notes: [InboxNote], undecided: Bool = false,
        to earlier: inout [SubscriptionEarlierPayment]
    ) {
        if let index = earlier.firstIndex(where: { $0.payment.isSamePayment(as: payment) }) {
            let have = Set(earlier[index].notes.map(\.id))
            earlier[index].notes += notes.filter { !have.contains($0.id) }
            earlier[index].undecided = earlier[index].undecided || undecided
            earlier[index].bind(to: payment)
            mergeBound(&earlier)
        } else {
            earlier.append(SubscriptionEarlierPayment(payment: payment, notes: notes, undecided: undecided))
        }
        var bare = earlier.filter(\.isBare).count
        earlier.removeAll { entry in
            guard entry.isBare, bare > remembered else { return false }
            bare -= 1
            return true
        }
    }
}

extension SubscriptionSnapshot {
    /// The failed payment this snapshot holds, when it holds one.
    public var paymentDue: SubscriptionPaymentDue? {
        if case .paymentDue(let due) = state { return due }
        return nil
    }
}

extension SubscriptionSnapshot {
    /// Whether this snapshot has no failed payment, or the one `previous`
    /// holds (`SubscriptionPaymentDue.isSamePayment`).
    public func holdsPayment(of previous: SubscriptionSnapshot?) -> Bool {
        guard case .paymentDue(let due) = state else { return true }
        guard case .paymentDue(let earlier)? = previous?.state else { return false }
        return earlier.isSamePayment(as: due)
    }
}

extension SubscriptionStoring {
    /// A store whose history can always be read leaves nothing undecided.
    public func undecidedPayment(account: UUID) -> SubscriptionPaymentDue? { nil }

    /// A store whose two answers cannot differ in whether they were read.
    public func held(account: UUID) -> SubscriptionHeld? {
        kept(account: account).map { SubscriptionHeld(snapshot: $0, undecided: undecidedPayment(account: account)) }
    }

    /// `keep`, answering only what was kept.
    @discardableResult
    public func save(_ snapshot: SubscriptionSnapshot, account: UUID) throws -> SubscriptionSnapshot {
        try keep(snapshot, account: account).snapshot
    }

    /// The snapshot kept for `account`; `.none` when it is unknown.
    public func load(account: UUID) -> SubscriptionSnapshot { kept(account: account) ?? .none }
}

/// A Stripe Checkout Session the service opened for a plan (FR-009): the
/// page to open in the browser. Its URL is never logged (ADR 0023).
public struct SubscriptionCheckout: Equatable, Sendable {
    public let url: URL
    public let plan: SubscriptionPlan
    public let expiresAt: Date?
    /// The service's id of this Checkout attempt, which names it to the
    /// status read and to Cancel. Nil from a service that answers none.
    public let attempt: String?

    public init(url: URL, plan: SubscriptionPlan, expiresAt: Date? = nil, attempt: String? = nil) {
        self.url = url
        self.plan = plan
        self.expiresAt = expiresAt
        self.attempt = attempt
    }
}

/// What the service knows of one Checkout the app opened (FR-010): still
/// open, paid, or ended with nothing paid.
public enum SubscriptionCheckoutStatus: String, Equatable, Sendable {
    case open, complete, expired
}

/// A page of Stripe's customer portal the service can open straight at
/// (FR-013 to FR-015). With no flow the portal opens at its front page,
/// which lists the receipts.
public enum SubscriptionPortalFlow: String, Sendable, CaseIterable {
    case paymentMethodUpdate = "payment_method_update"
    case subscriptionUpdate = "subscription_update"
    case subscriptionCancel = "subscription_cancel"
}

/// Why a call to the subscription service did not work.
public enum SubscriptionServiceError: Error, Equatable, Sendable {
    /// Billing is not set up at the service (its JSON 503), or this build has
    /// no subscription service.
    case notSetUp
    /// The service could not reach Stripe (its JSON 502).
    case stripeFailed
    /// No hosted session on this Mac, or the service's own refusal of it (401).
    case signedOut
    /// The hosted session could not be read from the Keychain. It is not a
    /// sign-out: nothing is sent and nothing on this Mac changes.
    case sessionUnreadable
    /// Checkout refused: a subscription has not ended (409).
    case alreadySubscribed
    case checkoutSettling
    case portalUnavailableDuringGrant
    /// The portal, a plan change or a cancel refused: no subscription to
    /// manage, or one already set to end (409).
    case nothingToManage
    case reviewUnavailable
    /// An upgrade was not paid, so the plan did not change (402): the payment
    /// was declined, or the bank needs the owner to authenticate it. The
    /// invoice, when the service named one, is Stripe's page to pay it on.
    case upgradeNotPaid(needsAuthentication: Bool, invoice: URL?)
    /// The service could not be reached, was busy, or a proxy answered.
    case unreachable
    /// An answer the app does not understand.
    case invalidResponse
}

/// The subscription service at the account host (FR-021, ADR 0023): reads
/// the owner's subscription and receipts, opens and cancels Checkout,
/// changes the plan, cancels the subscription, and opens Stripe's customer
/// portal.
public protocol SubscriptionServiceClient: Sendable {
    /// Whether this build has a subscription service at all. One that has
    /// none applies no plan feature: everything is on and nothing is
    /// counted (FR-192).
    var isAvailable: Bool { get }
    /// What is this owner's subscription?
    func subscription() async throws -> SubscriptionSnapshot
    /// The plans, in the order the page shows them, retired ones included,
    /// with the features and No subscription's settings (FR-191). Needs no
    /// sign-in at the service.
    func plans() async throws -> SubscriptionPlanList
    /// Opens Checkout for `plan`, or the owner's open session for it (FR-011).
    func openCheckout(for plan: SubscriptionPlan) async throws -> SubscriptionCheckout
    /// Expires `checkout`'s session while it is the owner's open Checkout
    /// (FR-010), so a newer Checkout is never ended, and answers what became
    /// of it: `expired`, or `complete` when a payment won the race. A Cancel
    /// the service cannot confirm throws, as does one of a Checkout with no
    /// attempt id, which an older service gives: nothing names it to end.
    func cancelCheckout(_ checkout: SubscriptionCheckout) async throws -> SubscriptionCheckoutStatus
    /// Whether `checkout`, named by its attempt id, or else by the plan and
    /// expiry the service gave it, is still open (FR-010). Reads and changes
    /// nothing, so it never ends another Checkout. Nil when the service
    /// cannot name such a Checkout of this owner: it has none, or the plan
    /// and expiry match more than one.
    func checkoutStatus(of checkout: SubscriptionCheckout) async throws -> SubscriptionCheckoutStatus?
    /// Opens Stripe's customer portal, at `flow` when one is given.
    func openPortal(_ flow: SubscriptionPortalFlow?) async throws -> URL
    /// The owner's paid receipts, newest first (FR-012).
    func receipts() async throws -> [SubscriptionReceipt]
    func review(_ operation: SubscriptionChangeOperation, plan: SubscriptionPlan?) async throws -> SubscriptionChangeReview
    func confirm(_ token: String) async throws -> SubscriptionSnapshot
    func billingHistory() async throws -> SubscriptionBillingHistory
    /// Moves the subscription to `plan`. An upgrade is charged at once and the
    /// plan changes only once it is paid (`upgradeNotPaid` otherwise); a
    /// downgrade is credited on the next invoice (FR-014, ADR 0053). Answers
    /// the subscription as it now is.
    func changePlan(to plan: SubscriptionPlan) async throws -> SubscriptionSnapshot
    /// Cancels the subscription at the end of the paid period (FR-015).
    /// Answers the subscription as it now is.
    func cancelSubscription() async throws -> SubscriptionSnapshot
    /// This client bound to the hosted session as it is now (its bearer, or
    /// the failure to read it): every call it makes is of that session, also
    /// one sent after another sign-in.
    func bound() -> any SubscriptionServiceClient
    /// This client with every request it starts bound to `gate`, one
    /// signed-in session's (`SessionGate`): once the gate is closed, none
    /// starts, whichever bearer it holds.
    func sending(while gate: SessionGate) -> any SubscriptionServiceClient
}

extension SubscriptionServiceClient {
    public var isAvailable: Bool { true }

    public func review(_ operation: SubscriptionChangeOperation, plan: SubscriptionPlan?) async throws -> SubscriptionChangeReview {
        throw SubscriptionServiceError.notSetUp
    }

    public func confirm(_ token: String) async throws -> SubscriptionSnapshot { throw SubscriptionServiceError.notSetUp }

    public func billingHistory() async throws -> SubscriptionBillingHistory {
        try await SubscriptionBillingHistory(receipts: receipts(), settlements: [])
    }

    /// A client with no session of its own is bound already.
    public func bound() -> any SubscriptionServiceClient { self }

    /// A client that sends nothing of a session's has nothing to gate.
    public func sending(while gate: SessionGate) -> any SubscriptionServiceClient { self }
}

/// The client of a build with no hosted session, so no subscription
/// service: there is no subscription, nothing can be bought, and no plan
/// feature is applied.
public struct NoSubscriptionService: SubscriptionServiceClient {
    public init() {}

    public var isAvailable: Bool { false }

    public func subscription() async throws -> SubscriptionSnapshot { .none }

    public func plans() async throws -> SubscriptionPlanList { .empty }

    public func openCheckout(for plan: SubscriptionPlan) async throws -> SubscriptionCheckout {
        throw SubscriptionServiceError.notSetUp
    }

    public func cancelCheckout(_ checkout: SubscriptionCheckout) async throws -> SubscriptionCheckoutStatus {
        throw SubscriptionServiceError.notSetUp
    }

    public func checkoutStatus(of checkout: SubscriptionCheckout) async throws -> SubscriptionCheckoutStatus? {
        throw SubscriptionServiceError.notSetUp
    }

    public func openPortal(_ flow: SubscriptionPortalFlow?) async throws -> URL {
        throw SubscriptionServiceError.notSetUp
    }

    public func receipts() async throws -> [SubscriptionReceipt] { [] }

    public func changePlan(to plan: SubscriptionPlan) async throws -> SubscriptionSnapshot {
        throw SubscriptionServiceError.notSetUp
    }

    public func cancelSubscription() async throws -> SubscriptionSnapshot {
        throw SubscriptionServiceError.notSetUp
    }
}

/// A subscription snapshot kept in memory: gone when the app quits.
public final class InMemorySubscriptionStore: SubscriptionStoring, @unchecked Sendable {
    public static let shared = InMemorySubscriptionStore()

    private let lock = NSLock()
    private var stored: [UUID: SubscriptionSnapshot] = [:]
    private var earlier: [UUID: [SubscriptionEarlierPayment]] = [:]

    public init() {}

    public func kept(account: UUID) -> SubscriptionSnapshot? { lock.withLock { stored[account] } }
    public func keep(_ snapshot: SubscriptionSnapshot, account: UUID) throws -> SubscriptionKept {
        lock.withLock {
            let kept = SubscriptionKept.keeping(snapshot, over: stored[account], earlier: &earlier[account, default: []])
            stored[account] = kept.snapshot
            return kept
        }
    }
}
