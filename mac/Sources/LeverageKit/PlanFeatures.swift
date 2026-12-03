import Foundation

/// A feature a plan can include (FR-189, docs/subscription/plan-features.md).
/// The list is fixed in code, in the contract's order: a feature that needs
/// new code to enforce is a new case here, not an admin setting.
public enum PlanFeature: String, CaseIterable, Codable, Sendable {
    case agents
    case apiTokens = "api_tokens"
    case hostedApps = "hosted_apps"
    case chat
    case analytics
    case imaginarium

    /// Agents, API tokens and hosted apps have a count; the rest are on or off.
    public var isCounted: Bool {
        switch self {
        case .agents, .apiTokens, .hostedApps: true
        case .chat, .analytics, .imaginarium: false
        }
    }
}

/// One feature's setting for a plan or for No subscription: on or off and,
/// for a counted feature that is on, its count. No count is unlimited.
public struct PlanFeatureSetting: Codable, Equatable, Sendable {
    public let enabled: Bool
    public let limit: Int?

    public init(enabled: Bool, limit: Int? = nil) {
        self.enabled = enabled
        self.limit = limit
    }

    /// What a feature the answer leaves out is: on, with no count, so an
    /// older service never locks anything.
    public static let unlimited = PlanFeatureSetting(enabled: true, limit: nil)

    enum CodingKeys: String, CodingKey { case enabled, limit }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabled, forKey: .enabled)
        // Written as `null` when there is no count, as the service writes it.
        try container.encode(limit, forKey: .limit)
    }
}

/// The settings of one plan or of No subscription, by feature. A key the app
/// does not know is ignored, and so is a setting it cannot read; a known
/// feature that is missing is on and unlimited.
public struct PlanFeatureSettings: Equatable, Sendable {
    public let settings: [PlanFeature: PlanFeatureSetting]

    public init(_ settings: [PlanFeature: PlanFeatureSetting] = [:]) {
        self.settings = settings
    }

    public subscript(feature: PlanFeature) -> PlanFeatureSetting { settings[feature] ?? .unlimited }
}

extension PlanFeatureSettings: Codable {
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        var settings: [PlanFeature: PlanFeatureSetting] = [:]
        for key in container.allKeys {
            guard let feature = PlanFeature(rawValue: key.stringValue),
                  let setting = try? container.decode(PlanFeatureSetting.self, forKey: key)
            else { continue }
            settings[feature] = setting
        }
        self.settings = settings
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        for (feature, setting) in settings {
            try container.encode(setting, forKey: Key(stringValue: feature.rawValue))
        }
    }
}

/// One feature as the service lists it: its key, its name and whether it is
/// counted. The key is kept as written, so a feature the app does not know
/// still reads.
public struct PlanFeatureInfo: Codable, Equatable, Sendable {
    public let key: String
    public let name: String
    public let counted: Bool

    public init(key: String, name: String, counted: Bool) {
        self.key = key
        self.name = name
        self.counted = counted
    }
}

/// The features of No subscription: a column of its own, not a plan, that
/// cannot be bought, and the service's lines for the features that are on.
public struct NoSubscriptionFeatures: Codable, Equatable, Sendable {
    public let features: PlanFeatureSettings
    public let featureLines: [String]

    public init(features: PlanFeatureSettings, featureLines: [String] = []) {
        self.features = features
        self.featureLines = featureLines
    }

    enum CodingKeys: String, CodingKey {
        case features
        case featureLines = "feature_lines"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        features = (try? container.decodeIfPresent(PlanFeatureSettings.self, forKey: .features)) ?? PlanFeatureSettings()
        featureLines = (try? container.decodeIfPresent([String].self, forKey: .featureLines)) ?? []
    }
}

/// The whole answer of `GET /subscription/plans`: the features, No
/// subscription's settings and the plans, retired ones included, in the
/// service's order. An answer from before plan features has only `plans`.
/// It is also what this Mac keeps of it, in the same shape.
public struct SubscriptionPlanList: Codable, Equatable, Sendable {
    public let features: [PlanFeatureInfo]
    /// Nil when the service did not answer it: then an owner with no
    /// subscription is limited in nothing.
    public let noSubscription: NoSubscriptionFeatures?
    public let plans: [SubscriptionPlanDetails]

    public init(
        plans: [SubscriptionPlanDetails], features: [PlanFeatureInfo] = [],
        noSubscription: NoSubscriptionFeatures? = nil
    ) {
        self.plans = plans
        self.features = features
        self.noSubscription = noSubscription
    }

    /// A list with nothing in it: what a build with no subscription service reads.
    public static let empty = SubscriptionPlanList(plans: [])

    /// The service's name for a feature, if it listed it.
    public func name(of feature: PlanFeature) -> String? {
        features.first { $0.key == feature.rawValue }?.name
    }

    enum CodingKeys: String, CodingKey {
        case features, plans
        case noSubscription = "no_subscription"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        plans = try container.decode([SubscriptionPlanDetails].self, forKey: .plans)
        features = (try? container.decodeIfPresent([PlanFeatureInfo].self, forKey: .features)) ?? []
        noSubscription = (try? container.decodeIfPresent(NoSubscriptionFeatures.self, forKey: .noSubscription)) ?? nil
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(plans, forKey: .plans)
        try container.encode(features, forKey: .features)
        try container.encodeIfPresent(noSubscription, forKey: .noSubscription)
    }
}

/// A counted feature over its plan's count (FR-194): how many the workspace
/// holds, and the plan's count.
public struct PlanOverCount: Equatable, Sendable {
    public let count: Int
    public let limit: Int

    public init(count: Int, limit: Int) {
        self.count = count
        self.limit = limit
    }
}

/// What the owner's plan lets the app do now (FR-192): the settings of the
/// subscription's plan, of No subscription, or none at all. Every way the
/// app cannot tell limits nothing.
public struct PlanEntitlements: Equatable, Sendable {
    /// Where the settings come from.
    public enum Source: Equatable, Sendable {
        /// Nothing is limited: a build with no subscription service, a list
        /// never read, or a plan the list does not have.
        case unlimited
        /// The subscription's plan, retired or not.
        case plan(SubscriptionPlan)
        /// No subscription, or one that ended.
        case noSubscription
    }

    public let source: Source
    /// The plan's name from the list; nil for No subscription and for nothing limited.
    public let planName: String?
    public let settings: PlanFeatureSettings

    public init(source: Source, planName: String? = nil, settings: PlanFeatureSettings = PlanFeatureSettings()) {
        self.source = source
        self.planName = planName
        self.settings = settings
    }

    /// Everything on and nothing counted.
    public static let unlimited = PlanEntitlements(source: .unlimited)

    /// Whether any feature can be limited at all.
    public var appliesLimits: Bool { source != .unlimited }

    public func setting(_ feature: PlanFeature) -> PlanFeatureSetting {
        appliesLimits ? settings[feature] : .unlimited
    }

    public func isEnabled(_ feature: PlanFeature) -> Bool { setting(feature).enabled }

    /// A counted feature's count: nil when there is none (unlimited, or a
    /// feature that is not counted), 0 when the feature is off.
    public func limit(_ feature: PlanFeature) -> Int? {
        guard feature.isCounted else { return nil }
        let setting = setting(feature)
        guard setting.enabled else { return 0 }
        return setting.limit
    }

    /// Whether one more can be added when `current` are already there.
    public func allowsAdding(_ feature: PlanFeature, current: Int) -> Bool {
        guard let limit = limit(feature) else { return true }
        return current < limit
    }

    /// Whether `count` is above the feature's count (FR-194).
    public func isOver(_ feature: PlanFeature, count: Int) -> Bool {
        guard let limit = limit(feature) else { return false }
        return count > limit
    }

    /// How many there are and the plan's count they are over, for the
    /// number with "Over your plan's N" beside it (FR-194); nil when
    /// `count` is within the count.
    public func overCount(_ feature: PlanFeature, count: Int) -> PlanOverCount? {
        guard isOver(feature, count: count), let limit = limit(feature) else { return nil }
        return PlanOverCount(count: count, limit: limit)
    }

    /// The settings the owner has (FR-192): those of the subscription's plan
    /// while it is active, has a payment due, or is cancelled but not yet
    /// ended, and No subscription's otherwise. `plans` is nil when the list
    /// has never been read.
    public static func resolve(
        state: SubscriptionState, now: Date, plans: SubscriptionPlanList?, serviceAvailable: Bool
    ) -> PlanEntitlements {
        guard serviceAvailable, let plans else { return .unlimited }
        let plan: SubscriptionPlan?
        switch state {
        case .none: plan = nil
        case .active(let active, _): plan = active
        case .paymentDue(let due): plan = due.plan
        case .cancelled(let cancelled, let endsOn): plan = endsOn > now ? cancelled : nil
        }
        if let plan {
            guard let details = plans.plans.details(for: plan) else { return .unlimited }
            return PlanEntitlements(source: .plan(plan), planName: details.name, settings: details.features)
        }
        guard let none = plans.noSubscription else { return .unlimited }
        return PlanEntitlements(source: .noSubscription, settings: none.features)
    }
}
