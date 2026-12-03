import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit

/// What each plan unlocks (FR-189 to FR-197,
/// docs/subscription/plan-features.md): the features of the plan list as
/// the service answers them, and who gets which. Every way the app cannot
/// tell fails open: nothing is limited.
@Suite("Plan features")
struct PlanFeaturesTests {
    /// The service's answer with every member the contract names, a feature
    /// key the app does not know, and a retired plan.
    static let listJSON = """
        {"features":[
           {"key":"agents","name":"Agents","counted":true},
           {"key":"api_tokens","name":"API tokens","counted":true},
           {"key":"hosted_apps","name":"Hosted apps","counted":true},
           {"key":"chat","name":"Chat and delegation","counted":false},
           {"key":"analytics","name":"Analytics","counted":false},
           {"key":"imaginarium","name":"Imaginarium","counted":false},
           {"key":"teleport","name":"Teleport","counted":false}],
         "no_subscription":{
           "features":{
             "agents":{"enabled":true,"limit":3},
             "api_tokens":{"enabled":true,"limit":1},
             "hosted_apps":{"enabled":true,"limit":1},
             "chat":{"enabled":false,"limit":null},
             "analytics":{"enabled":false,"limit":null},
             "imaginarium":{"enabled":true,"limit":null},
             "teleport":{"enabled":true,"limit":null}},
           "feature_lines":["Up to 3 agents","1 API token","1 hosted app","Imaginarium"]},
         "plans":[
           {"key":"plus","name":"Plus","amount_cents":2000,"currency":"usd","interval":"month",
            "includes":["Everything in Leverage"],"support":"Email","offered":true,
            "features":{
              "agents":{"enabled":true,"limit":8},
              "api_tokens":{"enabled":true,"limit":5},
              "hosted_apps":{"enabled":true,"limit":1},
              "chat":{"enabled":true,"limit":null},
              "analytics":{"enabled":true,"limit":null},
              "imaginarium":{"enabled":true,"limit":null}},
            "feature_lines":["Up to 8 agents","Up to 5 API tokens","1 hosted app","Chat and delegation",
              "Analytics","Imaginarium"]},
           {"key":"pro","name":"Pro","amount_cents":10000,"currency":"usd","interval":"month",
            "includes":[],"support":"","offered":true,
            "features":{
              "agents":{"enabled":true,"limit":null},
              "api_tokens":{"enabled":true,"limit":null},
              "chat":{"enabled":true,"limit":null},
              "analytics":{"enabled":false,"limit":null},
              "imaginarium":{"enabled":true,"limit":null}},
            "feature_lines":["Unlimited agents"]},
           {"key":"starter","name":"Starter","amount_cents":700,"currency":"usd","interval":"month",
            "includes":[],"support":"","offered":false,
            "features":{
              "agents":{"enabled":true,"limit":5},
              "chat":{"enabled":true,"limit":null}},
            "feature_lines":["Up to 5 agents"]}
         ]}
        """

    static func list() throws -> SubscriptionPlanList {
        try JSONDecoder().decode(SubscriptionPlanList.self, from: Data(listJSON.utf8))
    }

    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let later = now.addingTimeInterval(86_400)
    static let earlier = now.addingTimeInterval(-86_400)

    static func resolve(
        _ state: SubscriptionState, plans: SubscriptionPlanList?, serviceAvailable: Bool = true
    ) -> PlanEntitlements {
        PlanEntitlements.resolve(state: state, now: now, plans: plans, serviceAvailable: serviceAvailable)
    }

    // MARK: the features

    @Test("the features are fixed in code, in the contract's order, and three are counted")
    func fixedList() {
        #expect(PlanFeature.allCases.map(\.rawValue) == [
            "agents", "api_tokens", "hosted_apps", "chat", "analytics", "imaginarium",
        ])
        #expect(PlanFeature.allCases.filter(\.isCounted) == [.agents, .apiTokens, .hostedApps])
    }

    // MARK: decoding

    @Test("the answer's features, No subscription and each plan's features and lines decode; unknown keys are ignored")
    func decodes() throws {
        let list = try Self.list()
        #expect(list.features.map(\.key) == [
            "agents", "api_tokens", "hosted_apps", "chat", "analytics", "imaginarium", "teleport",
        ])
        #expect(list.features.first?.name == "Agents")
        #expect(list.features.first?.counted == true)
        #expect(list.name(of: .chat) == "Chat and delegation")
        let none = try #require(list.noSubscription)
        #expect(none.featureLines == ["Up to 3 agents", "1 API token", "1 hosted app", "Imaginarium"])
        #expect(none.features[.hostedApps] == PlanFeatureSetting(enabled: true, limit: 1))
        #expect(none.features[.agents] == PlanFeatureSetting(enabled: true, limit: 3))
        #expect(none.features[.chat] == PlanFeatureSetting(enabled: false, limit: nil))
        #expect(none.features.settings.count == 6)
        let plus = try #require(list.plans.first)
        #expect(plus.features[.agents] == PlanFeatureSetting(enabled: true, limit: 8))
        #expect(plus.featureLines.first == "Up to 8 agents")
        #expect(plus.cardLines == plus.featureLines + ["Everything in Leverage"])
        #expect(list.plans.map(\.key) == ["plus", "pro", "starter"])
    }

    @Test("an answer from before plan features decodes with none, and a bad member is left out, not fatal")
    func decodesOlderAndBadAnswers() throws {
        let old = try JSONDecoder().decode(SubscriptionPlanList.self, from: Data(SubscriptionTests.planListJSON.utf8))
        #expect(old.features.isEmpty)
        #expect(old.noSubscription == nil)
        #expect(old.plans.map(\.key) == ["pro", "legacy"])
        #expect(old.plans[0].features.settings.isEmpty)
        #expect(old.plans[0].featureLines.isEmpty)
        #expect(old.plans[0].cardLines == ["Everything in Leverage"])

        let odd = """
            {"features":"nope","no_subscription":{"features":{"agents":{"enabled":"yes"},
              "chat":{"enabled":false,"limit":null}}},
             "plans":[{"key":"plus","name":"Plus","amount_cents":2000,"currency":"usd","interval":"month",
               "features":[1,2],"feature_lines":"no"}]}
            """
        let list = try JSONDecoder().decode(SubscriptionPlanList.self, from: Data(odd.utf8))
        #expect(list.features.isEmpty)
        let none = try #require(list.noSubscription)
        #expect(none.features.settings.keys.sorted { $0.rawValue < $1.rawValue } == [.chat])
        #expect(none.featureLines.isEmpty)
        #expect(list.plans[0].features.settings.isEmpty)
        #expect(list.plans[0].featureLines.isEmpty)
    }

    @Test("a list written by this Mac reads back the same, features and lines included")
    func roundTrip() throws {
        let list = try Self.list()
        let data = try JSONEncoder().encode(list)
        let again = try JSONDecoder().decode(SubscriptionPlanList.self, from: data)
        #expect(again == list)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["no_subscription"] != nil)
        let plans = try #require(object["plans"] as? [[String: Any]])
        #expect(plans[0]["feature_lines"] != nil)
        #expect((plans[0]["features"] as? [String: Any])?["api_tokens"] != nil)
    }

    // MARK: who gets which features

    @Test("an active subscription, a payment due and a cancelled one not yet ended get their plan's features")
    func subscribedOwners() throws {
        let list = try Self.list()
        let due = SubscriptionPaymentDue(plan: .plus, amountCents: 2000, declinedOn: Self.earlier, payBy: Self.later)
        let states: [SubscriptionState] = [
            .active(plan: .plus, renewsOn: Self.later), .paymentDue(due), .cancelled(plan: .plus, endsOn: Self.later),
        ]
        for state in states {
            let resolved = Self.resolve(state, plans: list)
            #expect(resolved.source == .plan(.plus))
            #expect(resolved.planName == "Plus")
            #expect(resolved.limit(.agents) == 8)
            #expect(resolved.limit(.apiTokens) == 5)
            #expect(resolved.isEnabled(.chat))
            #expect(resolved.allowsAdding(.agents, current: 7))
            #expect(!resolved.allowsAdding(.agents, current: 8))
        }
    }

    @Test("a retired plan still gives its features")
    func retiredPlan() throws {
        let resolved = Self.resolve(.active(plan: .starter, renewsOn: Self.later), plans: try Self.list())
        #expect(resolved.source == .plan(.starter))
        #expect(resolved.limit(.agents) == 5)
        // A known feature the plan leaves out is on and unlimited.
        #expect(resolved.limit(.apiTokens) == nil)
        #expect(resolved.isEnabled(.analytics))
    }

    @Test("no subscription, or one that ended, gets No subscription's features")
    func noSubscription() throws {
        let list = try Self.list()
        for state in [SubscriptionState.none, .cancelled(plan: .plus, endsOn: Self.earlier),
                      .cancelled(plan: .plus, endsOn: Self.now)] {
            let resolved = Self.resolve(state, plans: list)
            #expect(resolved.source == .noSubscription)
            #expect(resolved.planName == nil)
            #expect(resolved.limit(.agents) == 3)
            #expect(resolved.limit(.apiTokens) == 1)
            #expect(!resolved.isEnabled(.chat))
            #expect(!resolved.isEnabled(.analytics))
            #expect(resolved.isEnabled(.imaginarium))
            #expect(resolved.allowsAdding(.agents, current: 2))
            #expect(!resolved.allowsAdding(.agents, current: 3))
            #expect(!resolved.allowsAdding(.apiTokens, current: 1))
        }
    }

    @Test("a counted feature that is off allows none, and one with no count allows any number")
    func countedOffAndUnlimited() throws {
        let list = try Self.list()
        let off = PlanEntitlements(
            source: .noSubscription, settings: PlanFeatureSettings([.hostedApps: PlanFeatureSetting(enabled: false)]))
        #expect(!off.isEnabled(.hostedApps))
        #expect(off.limit(.hostedApps) == 0)
        #expect(!off.allowsAdding(.hostedApps, current: 0))
        // Every account gets one hosted app without a subscription.
        #expect(Self.resolve(.none, plans: list).limit(.hostedApps) == 1)
        let pro = Self.resolve(.active(plan: .pro, renewsOn: Self.later), plans: list)
        #expect(pro.limit(.agents) == nil)
        #expect(pro.allowsAdding(.agents, current: 10_000))
        #expect(!pro.isOver(.agents, count: 10_000))
        #expect(!pro.isEnabled(.analytics))
        // Pro's answer leaves hosted apps out: on and unlimited.
        #expect(pro.isEnabled(.hostedApps))
        #expect(pro.limit(.hostedApps) == nil)
        // A feature that is not counted has no count.
        #expect(pro.limit(.chat) == nil)
    }

    @Test("over the count is a number above it; at the count is not over")
    func over() throws {
        let none = Self.resolve(.none, plans: try Self.list())
        #expect(!none.isOver(.agents, count: 3))
        #expect(none.isOver(.agents, count: 4))
        #expect(!none.isOver(.chat, count: 99))
        // Over the count gives both numbers: how many there are and the plan's count (FR-194).
        #expect(none.overCount(.agents, count: 4) == PlanOverCount(count: 4, limit: 3))
        #expect(none.overCount(.agents, count: 3) == nil)
        #expect(PlanEntitlements.unlimited.overCount(.agents, count: 99) == nil)
    }

    // MARK: failing open

    @Test("a build with no subscription service limits nothing, whatever the list says")
    func noService() throws {
        let resolved = Self.resolve(.none, plans: try Self.list(), serviceAvailable: false)
        #expect(resolved == .unlimited)
        #expect(!resolved.appliesLimits)
        for feature in PlanFeature.allCases {
            #expect(resolved.isEnabled(feature))
            #expect(resolved.limit(feature) == nil)
            #expect(resolved.allowsAdding(feature, current: 1_000))
        }
    }

    @Test("a build that never read the plans limits nothing")
    func neverRead() {
        #expect(Self.resolve(.none, plans: nil) == .unlimited)
        #expect(Self.resolve(.active(plan: .plus, renewsOn: Self.later), plans: nil) == .unlimited)
    }

    @Test("a plan that is not in the list read limits nothing")
    func planNotListed() throws {
        let resolved = Self.resolve(.active(plan: SubscriptionPlan(key: "team"), renewsOn: Self.later), plans: try Self.list())
        #expect(resolved == .unlimited)
    }

    @Test("an older service that answers no No subscription limits nothing for an owner without one")
    func olderService() throws {
        let old = try JSONDecoder().decode(SubscriptionPlanList.self, from: Data(SubscriptionTests.planListJSON.utf8))
        #expect(Self.resolve(.none, plans: old) == .unlimited)
        let pro = Self.resolve(.active(plan: SubscriptionPlan(key: "pro"), renewsOn: Self.later), plans: old)
        for feature in PlanFeature.allCases {
            #expect(pro.isEnabled(feature))
            #expect(pro.limit(feature) == nil)
        }
    }
}
