import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

/// "The row, the menu, the appearance settings, and the Rules tab work with no
/// subscription service at all" (PRD, Acceptance criteria for Subscription).
/// A build without a hosted session gets `NoSubscriptionService` (Live.swift),
/// and so do these tests. The service here records every call it is given, so
/// the tests can say which calls were made while the owner used each of the
/// four things, and that nothing was bought, changed or cancelled.
@MainActor
@Suite("No subscription service")
struct NoSubscriptionServiceTests {
    /// `NoSubscriptionService`, recording what it is asked.
    private final class RecordingService: SubscriptionServiceClient, @unchecked Sendable {
        let inner = NoSubscriptionService()
        let calls = Locked<[String]>([])

        var isAvailable: Bool { inner.isAvailable }

        private func record(_ name: String) { calls.update { $0.append(name) } }

        func subscription() async throws -> SubscriptionSnapshot {
            record("subscription")
            return try await inner.subscription()
        }

        func plans() async throws -> SubscriptionPlanList {
            record("plans")
            return try await inner.plans()
        }

        func openCheckout(for plan: SubscriptionPlan) async throws -> SubscriptionCheckout {
            record("openCheckout")
            return try await inner.openCheckout(for: plan)
        }

        func cancelCheckout() async throws {
            record("cancelCheckout")
            try await inner.cancelCheckout()
        }

        func openPortal(_ flow: SubscriptionPortalFlow?) async throws -> URL {
            record("openPortal")
            return try await inner.openPortal(flow)
        }

        func receipts() async throws -> [SubscriptionReceipt] {
            record("receipts")
            return try await inner.receipts()
        }

        func changePlan(to plan: SubscriptionPlan) async throws -> SubscriptionSnapshot {
            record("changePlan")
            return try await inner.changePlan(to: plan)
        }

        func cancelSubscription() async throws -> SubscriptionSnapshot {
            record("cancelSubscription")
            return try await inner.cancelSubscription()
        }
    }

    /// The fakes of the shell tests, with the recording service in place of theirs.
    private final class Runtime: AppRuntime, @unchecked Sendable {
        let base = FakeAppRuntime()
        let service = RecordingService()
        var server: any ServerSupervising { base.server }
        var helper: any HelperSupervising { base.helper }
        var sessions: any SessionStoring { base.sessions }
        var subscriptionStore: any SubscriptionStoring { base.subscriptionStore }
        var subscriptionPlansStore: any SubscriptionPlansStoring { base.subscriptionPlansStore }
        var subscriptionService: any SubscriptionServiceClient { service }
    }

    private struct Signed {
        let model: AppModel
        let context: ScreenContext
        let runtime: Runtime
        let owner: FakeOwnerAPI
    }

    /// Calls that spend, change or end a subscription, or open a page of the service.
    private static let acting: Set<String> = [
        "openCheckout", "cancelCheckout", "openPortal", "changePlan", "cancelSubscription",
    ]

    private func signedIn(rules: [RuleRow] = []) async throws -> Signed {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        rig.owner.script {
            $0.ownerIdentity = { OwnerSessionIdentity(emailAddress: ShellFixtures.madeUpEmail, asOfSeq: 12) }
            $0.listRules = { RulesList(rules: rules) }
            $0.disableRule = { _, key in .completed(.object([:]), key: key.value, command: .disableRule) }
        }
        let runtime = Runtime()
        try runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        let owner = rig.owner
        let model = AppModel(runtime: runtime, makeOwnerAPI: { _, _ in owner }, pollInterval: .milliseconds(5))
        await model.launch()
        let context = try #require(model.screens)
        await context.loadOwnerIdentity()
        return Signed(model: model, context: context, runtime: runtime, owner: owner)
    }

    // MARK: the configuration

    @Test("a runtime that names no subscription service, and a build without a hosted session, have none")
    func configuration() throws {
        struct Bare: AppRuntime {
            var server: any ServerSupervising { FakeServer() }
            var helper: any HelperSupervising { FakeHelper() }
            var sessions: any SessionStoring { FakeSessionStore() }
        }
        #expect(Bare().subscriptionService is NoSubscriptionService)
        #expect(!Bare().subscriptionService.isAvailable)
        // Live.swift picks the client by build: a hosted session only in the public build.
        let live = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: "Sources/LeverageApp/Live.swift"), encoding: .utf8)
        let start = try #require(live.range(of: "#else\n        let releaseGate: ReleaseGate? = nil"))
        let end = try #require(live.range(of: "#endif", range: start.upperBound..<live.endIndex))
        let other = live[start.upperBound..<end.lowerBound]
        #expect(other.contains("NoSubscriptionService()"))
        #expect(!other.contains("HostedSubscriptionClient"))
    }

    // MARK: the row and the menu

    @Test("the row says No subscription with no problem, nothing is offered, and no plan feature is limited")
    func row() async throws {
        let s = try await signedIn()
        let subscription = s.context.subscription
        await subscription.refresh()
        await subscription.refreshPlans()

        #expect(subscription.rowLine == SubscriptionLine(text: "No subscription", isProblem: false))
        #expect(subscription.menuLine == "No subscription")
        #expect(AccountMenu.accessibilityValue(email: ShellFixtures.madeUpEmail, line: subscription.rowLine.text)
            == "\(ShellFixtures.madeUpEmail), No subscription")
        #expect(subscription.paymentDue == nil)
        #expect(subscription.needsYouRows.isEmpty, "no Subscription item in Needs you")
        #expect(subscription.offeredPlans.isEmpty, "no plan is offered")
        #expect(subscription.entitlements == .unlimited)
        for feature in PlanFeature.allCases {
            #expect(subscription.entitlements.isEnabled(feature), "\(feature) is locked")
            #expect(subscription.entitlements.limit(feature) == nil, "\(feature) is counted")
        }
        #expect(await subscription.entitlementsForCount() == .unlimited)
        #expect(AgentFixtures.draws(AccountMenu(context: s.context, settingsAreOpen: false, signOut: {}), width: 300, height: 80))
        #expect(Set(s.runtime.service.calls.value).isDisjoint(with: Self.acting), "\(s.runtime.service.calls.value)")
    }

    @Test("the menu opens with the email and No subscription, and Settings and Sign out act")
    func menu() async throws {
        _ = NSApplication.shared
        let s = try await signedIn()
        let anchor = AccountMenuAnchor()
        let menu = anchor.makeMenu(title: s.context.ownerEmail ?? "", planLine: s.context.subscription.menuLine)
        #expect(menu.items.map(\.title) == [
            ShellFixtures.madeUpEmail, "No subscription", ShellCopy.subscription.text, ShellCopy.settings.text, "",
            ShellCopy.signOut.text,
        ])
        #expect(menu.items[3].isEnabled && menu.items[3].keyEquivalent == ",")
        #expect(menu.items[5].isEnabled)

        // Settings opens Settings, with no call to a subscription service.
        let opened = Locked(0)
        menu.performActionForItem(at: 3)
        AccountMenu.perform(anchor.choice, openSettings: { opened.update { $0 += 1 } }, signOut: {})
        #expect(opened.value == 1)

        // Subscription only moves to its page: it reads nothing and buys nothing by itself.
        menu.performActionForItem(at: 2)
        AccountMenu.perform(
            anchor.choice, openSubscription: { s.context.navigator.show(.subscription) }, openSettings: {}, signOut: {})
        #expect(s.context.navigator.place == .subscription)
        #expect(s.runtime.service.calls.value.isEmpty, "\(s.runtime.service.calls.value)")

        // Sign out signs out.
        let signOut = AccountMenu.perform(.signOut, openSettings: {}, signOut: { await s.model.signOut() })
        await signOut?.value
        #expect(s.model.screens == nil)
        #expect(try s.runtime.sessions.load() == nil)
        #expect(s.runtime.service.calls.value.isEmpty, "\(s.runtime.service.calls.value)")
    }

    // MARK: the appearance settings

    @Test("the appearance settings draw and change the choice, with no subscription call and no error")
    func appearance() async throws {
        let s = try await signedIn()
        let name = "leverage-no-subscription-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preference = AppStorage(wrappedValue: AppAppearance.system, AppAppearance.preferenceKey, store: defaults)
        for appearance in AppAppearance.allCases {
            preference.wrappedValue = appearance
            #expect(defaults.string(forKey: AppAppearance.preferenceKey) == appearance.rawValue)
            let view = AppearanceSettingsView(selection: .constant(appearance))
                .preferredColorScheme(appearance.colorScheme)
            #expect(AgentFixtures.draws(view, width: 460, height: 180))
        }
        #expect(s.runtime.service.calls.value.isEmpty, "\(s.runtime.service.calls.value)")
    }

    // MARK: the Rules tab

    @Test("the Rules tab shows its rules, a switch acts, and Analytics is not locked")
    func rulesTab() async throws {
        let rows = try RulesFixtures.shippedRows()
        let s = try await signedIn(rules: rows)
        let model = RulesModel(api: s.owner, calendar: RulesFixtures.utc, locale: RulesFixtures.usEnglish)
        await model.load()
        try #require(model.state == .loaded)
        try #require(!model.lines.isEmpty)
        #expect(AgentFixtures.draws(RulesContent(model: model, change: { _ in }, add: {}), width: 1100, height: 900))

        // The Rules tab holds Analytics beside it; with no service it is on, never the locked panel.
        #expect(s.context.subscription.entitlements.isEnabled(.analytics))

        s.owner.forgetCalls()
        let line = try #require(model.lines.first { $0.row.rule.enabled })
        await model.setEnabled(line.id, to: false)
        #expect(s.owner.calls.map(\.operation) == [.disableRule, .listRules])
        #expect(model.failure == nil, "no error is shown")
        #expect(Set(s.runtime.service.calls.value).isDisjoint(with: Self.acting), "\(s.runtime.service.calls.value)")
    }

    // MARK: the reads

    @Test("the only calls a launch and the app's reads make are the two reads that the service answers with nothing")
    func readsOnly() async throws {
        let s = try await signedIn()
        let subscription = s.context.subscription
        await subscription.refresh()
        await subscription.refreshPlans()
        #expect(Set(s.runtime.service.calls.value).isSubset(of: ["subscription", "plans"]), "\(s.runtime.service.calls.value)")
        #expect(subscription.state == .none)
        #expect(s.runtime.subscriptionStore.load() == .none, "the Mac kept no subscription from those reads")
    }
}
