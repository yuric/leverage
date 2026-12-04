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

        func cancelCheckout(_ checkout: SubscriptionCheckout) async throws -> SubscriptionCheckoutStatus {
            record("cancelCheckout")
            return try await inner.cancelCheckout(checkout)
        }

        func checkoutStatus(of checkout: SubscriptionCheckout) async throws -> SubscriptionCheckoutStatus? {
            record("checkoutStatus")
            return try await inner.checkoutStatus(of: checkout)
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
        var notifier: any Notifying { base.notifier }
        var inboxCursor: any InboxCursorStoring { base.inboxCursor }
        var setupProgress: any SetupProgressStoring { base.setupProgress }
        var hosting: (any HostingAPI)? { base.hosting }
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

    /// The made-up rules of the Rules tab, whose switches the fake server remembers.
    private nonisolated static let ruleNumbers = [11, 12, 13]

    private func signedIn() async throws -> Signed {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let enabled = Locked<[UUID: Bool]>(Dictionary(
            uniqueKeysWithValues: Self.ruleNumbers.map { (RulesFixtures.id($0), true) }))
        @Sendable func flip(_ id: UUID, to on: Bool, _ key: IdempotencyKey, _ command: CommandName) -> PlainOutcome {
            enabled.update { $0[id] = on }
            return .completed(.object([:]), key: key.value, command: command)
        }
        rig.owner.script {
            $0.ownerIdentity = { OwnerSessionIdentity(emailAddress: ShellFixtures.madeUpEmail, asOfSeq: 12) }
            // The setup assistant's three reads, which decide that setup is over, and the Analytics figures.
            $0.board = { NeedsYouFixtures.board() }
            $0.credentials = { NeedsYouFixtures.credentials() }
            $0.seats = { SeatsList(seats: [], asOfSeq: 32) }
            $0.analytics = { _, _, _ in try AnalyticsFixtures.figures() }
            $0.listRules = {
                RulesList(rules: Self.ruleNumbers.map { number in
                    RulesFixtures.row(
                        number: number, name: "Made-up rule \(number)",
                        enabled: enabled.value[RulesFixtures.id(number)] ?? true)
                })
            }
            $0.enableRule = { id, key in flip(id, to: true, key, .enableRule) }
            $0.disableRule = { id, key in flip(id, to: false, key, .disableRule) }
        }
        let runtime = Runtime()
        runtime.base.fakeSetupProgress.stored.value = .finished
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
        // The drawn row names the owner and, under it, "No subscription".
        let drawn = HostedViewProbe(
            AccountMenu(context: s.context, settingsAreOpen: false, signOut: {}), width: 300, height: 80)
        let rowText = try drawn.text()
        #expect(rowText.contains(ShellFixtures.madeUpEmail.prefix(5).lowercased()), "the email is not drawn: \(rowText)")
        #expect(rowText.contains("no subscription"), "the subscription line is not drawn: \(rowText)")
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

        // Choosing Subscription only moves to its page; the page's own reads are checked below.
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

    /// Settings' appearance choice, bound to a preference of the test's own, as the Settings window binds it.
    private struct BoundAppearance: View {
        @AppStorage(AppAppearance.preferenceKey, store: BoundAppearance.defaults) private var appearance = AppAppearance.system
        nonisolated(unsafe) static var defaults = UserDefaults.standard

        var body: some View { AppearanceSettingsView(selection: $appearance) }
    }

    @Test("pressing an appearance choice saves it, and Settings opened again draws it chosen, with no subscription call and no error")
    func appearance() async throws {
        let s = try await signedIn()
        let name = "leverage-no-subscription-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        BoundAppearance.defaults = defaults
        defer { BoundAppearance.defaults = .standard }
        func label(_ appearance: AppAppearance) -> String { appearance == .system ? "same as" : appearance.label.text }
        func settings() -> HostedViewProbe { HostedViewProbe(BoundAppearance(), width: 480, height: 260) }
        // What Settings draws with each choice chosen: three pictures that differ.
        var drawn: [AppAppearance: Data] = [:]
        for appearance in AppAppearance.allCases {
            drawn[appearance] = try HostedViewProbe(
                AppearanceSettingsView(selection: .constant(appearance)), width: 480, height: 260).picture()
        }
        try #require(Set(drawn.values).count == AppAppearance.allCases.count, "the choices are not told apart")
        #expect(defaults.string(forKey: AppAppearance.preferenceKey) == nil)
        // With nothing saved, Settings draws the default chosen.
        #expect(try settings().picture() == drawn[.system])
        for appearance in [AppAppearance.dark, .light, .system, .dark] {
            try settings().click(containing: label(appearance))
            #expect(
                defaults.string(forKey: AppAppearance.preferenceKey) == appearance.rawValue,
                "pressing \(appearance.label.text) saved \(String(describing: defaults.string(forKey: AppAppearance.preferenceKey)))")
            // Opened again on the same store, before any press: the saved choice is the one drawn chosen.
            #expect(try settings().picture() == drawn[appearance], "Settings does not draw \(appearance.label.text) chosen")
        }
        #expect(s.runtime.service.calls.value.isEmpty, "\(s.runtime.service.calls.value)")
    }

    // MARK: the Rules tab

    @Test("the owner turns a rule off with its switch and the Rules tab shows it off, with no error and no billing call")
    func ruleSwitch() async throws {
        let s = try await signedIn()
        let model = RulesModel(api: s.owner, calendar: RulesFixtures.utc, locale: RulesFixtures.usEnglish)
        await model.load()
        try #require(model.lines.count == Self.ruleNumbers.count)
        try #require(model.lines.allSatisfy { $0.isOn })
        let probe = HostedViewProbe(
            RulesContent(model: model, change: { _ in }, add: {}).padding(), width: 900, height: 700)
        s.owner.forgetCalls()
        // Each rule's switch is a control of its own, in the order of the rules: press the first.
        let switches = probe.controls(named: "PlatformSwitch")
        try #require(switches.count == Self.ruleNumbers.count, "switches: \(switches.count)")
        switches[0].performClick(nil)
        _ = await ShellFixtures.eventually { s.owner.calls.contains { $0.operation == .disableRule } }
        let disabled = s.owner.calls.filter { $0.operation == .disableRule }
        try #require(disabled.count == 1, "the switch did not act: \(s.owner.calls.map(\.operation))")
        #expect(await ShellFixtures.eventually { model.lines.filter(\.isOn).count == Self.ruleNumbers.count - 1 })
        let off = model.lines.filter { !$0.isOn }
        #expect(off.count == 1 && off[0].id.contractString == disabled[0].path["id"])
        #expect(model.failure == nil, "no error is shown")
        #expect(Set(s.runtime.service.calls.value).isDisjoint(with: Self.acting), "\(s.runtime.service.calls.value)")
    }

    @Test("the Rules tab opens its Analytics section with the figures the server sent, and the locked panel is not shown")
    func analyticsOpens() async throws {
        let s = try await signedIn()
        // Setup is over: the app, not the assistant, is what the window shows.
        await s.context.setup.load()
        try #require(s.context.setup.presentation == .none)
        s.context.navigator.show(.rules)
        let probe = HostedViewProbe(RootView(model: s.model), width: 1400, height: 900)
        try probe.choose(segment: AnalyticsCopy.title.text)
        try #require(
            await ShellFixtures.eventually { s.owner.calls.contains { $0.operation == .getAnalytics } },
            "the Analytics read was not made")
        // The figures arrive after the read: wait, letting the app's tasks run, until they are drawn.
        _ = await ShellFixtures.eventually(timeout: .seconds(10)) {
            probe.settle(0.1)
            return ((try? probe.text()) ?? "").contains("tasks done")
        }
        let analytics = try probe.text()
        let locked = SubscriptionCopy.locked("Analytics").lowercased()
        #expect(
            !analytics.contains(String(locked.prefix(24))), "the locked panel is shown: \(analytics)")
        // A figure of the response, which the error screen has none of.
        #expect(analytics.contains("tasks done"), "the figures are not shown: \(analytics)")
        #expect(analytics.contains("median time to done"), "the figures are not shown: \(analytics)")
        #expect(Set(s.runtime.service.calls.value).isDisjoint(with: Self.acting), "\(s.runtime.service.calls.value)")
    }

    @Test("choosing Subscription in the hosted shell opens its page and reads again, and buys nothing")
    func menuOpensThePage() async throws {
        let s = try await signedIn()
        await s.context.setup.load()
        try #require(s.context.setup.presentation == .none)
        s.context.navigator.show(.board)
        let probe = HostedViewProbe(RootView(model: s.model), width: 1400, height: 900)
        // The shell's start-up reads are over; only what the choice causes is counted.
        _ = await ShellFixtures.eventually { s.context.ownerEmail != nil }
        probe.settle()
        s.runtime.service.calls.value = []
        let anchor = try #require(probe.views(ofType: AccountMenuAnchor.self).first, "the shell has no account menu")
        let menu = anchor.makeMenu(title: s.context.ownerEmail ?? "", planLine: s.context.subscription.menuLine)
        menu.performActionForItem(at: 2)
        AccountMenu.perform(
            anchor.choice, openSubscription: { s.context.navigator.show(.subscription) }, openSettings: {}, signOut: {})
        try #require(s.context.navigator.place == .subscription)
        try #require(
            await ShellFixtures.eventually { s.runtime.service.calls.value.contains("plans") },
            "the page read nothing: \(s.runtime.service.calls.value)")
        probe.settle()
        // The destination is drawn: the Subscription page's own text, not a blank.
        let page = try probe.text()
        let none = SubscriptionCopy.noSubscriptionService.text.lowercased()
        #expect(page.contains(String(none.prefix(24))), "the Subscription page is not shown: \(page)")
        let calls = s.runtime.service.calls.value
        #expect(calls.contains("subscription") && calls.contains("plans"), "\(calls)")
        #expect(Set(calls).isDisjoint(with: Self.acting), "\(calls)")
    }

    // MARK: the Subscription page

    @Test("opening the Subscription page reads the subscription and the plans (FR-197) and makes no billing call")
    func pageReads() async throws {
        let s = try await signedIn()
        s.runtime.service.calls.value = []
        s.context.navigator.show(.subscription)
        let probe = HostedViewProbe(
            SubscriptionContent(model: s.context.subscriptionPage, email: s.context.ownerEmail),
            width: 700, height: 600)
        #expect(await ShellFixtures.eventually { s.runtime.service.calls.value.contains("plans") })
        probe.settle()
        let calls = s.runtime.service.calls.value
        #expect(calls.contains("subscription") && calls.contains("plans"), "\(calls)")
        // A build with no service says so in one plain sentence: no failure, no Try again (V93).
        let page = try probe.text()
        #expect(SubscriptionCopy.noSubscriptionService.text == "This build of Leverage has no subscriptions.")
        #expect(page.contains("this build of leverage has no subscriptions"), "the page does not say so: \(page)")
        #expect(!page.contains("could not be read"), "the page reads as a failure: \(page)")
        #expect(!page.contains("try again"), "Try again is offered: \(page)")
        #expect(s.context.subscriptionPage.hasNoService)
        #expect(Set(calls).isSubset(of: ["subscription", "plans", "receipts"]), "\(calls)")
        #expect(Set(calls).isDisjoint(with: Self.acting), "\(calls)")
    }

    // MARK: the reads

    @Test("the only calls a launch and the app's reads make are the two reads that the service answers with nothing")
    func readsOnly() async throws {
        let s = try await signedIn()
        let subscription = s.context.subscription
        await subscription.refresh()
        await subscription.refreshPlans()
        #expect(s.runtime.service.calls.value == ["subscription", "plans"], "\(s.runtime.service.calls.value)")
        #expect(subscription.state == .none)
        #expect(s.runtime.subscriptionStore.load(account: FakeSubscriptionStore.account) == .none,
                "the Mac kept no subscription from those reads")
    }
}
