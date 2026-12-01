import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

/// The Subscription page (FR-007 to FR-018) with a fake subscription service
/// and a fake browser: what the page shows in each state, choosing and
/// paying in the browser, Stripe's customer portal, each failure, the
/// account menu's Subscription entry and the Needs you item's two choices.
@MainActor
@Suite("Subscription page")
struct SubscriptionPageModelTests {
    typealias Fixture = SubscriptionModelTests

    static let renews = Fixture.day("2027-02-15")
    nonisolated static let checkoutPage = URL(string: "https://checkout.stripe.com/c/pay/cs_test_made_up")!
    nonisolated static let portalPage = URL(string: "https://billing.stripe.com/p/session/test_made_up")!
    static let visa = SubscriptionPaymentMethod(kind: .card, brand: "visa", last4: "4242", expMonth: 12, expYear: 2030)

    /// A page on a subscription that starts at `stored`, whose service and
    /// browser the test reads back.
    final class Rig {
        let service = FakeSubscriptionService()
        let store: FakeSubscriptionStore
        let opened = Locked<[URL]>([])
        let browserWorks = Locked(true)
        let subscription: SubscriptionModel
        let page: SubscriptionPageModel

        @MainActor
        init(stored: SubscriptionSnapshot = .none) {
            store = FakeSubscriptionStore(stored: stored)
            subscription = SubscriptionModel(
                store: store, service: service, notifier: FakeNotifier(), clock: Fixture.clock)
            let opened = opened
            let browserWorks = browserWorks
            page = SubscriptionPageModel(
                subscription: subscription, service: service,
                openURL: { url in
                    opened.update { $0.append(url) }
                    return browserWorks.value
                },
                pollInterval: .milliseconds(10))
            service.checkoutAnswer.value = { SubscriptionCheckout(url: SubscriptionPageModelTests.checkoutPage, plan: $0) }
            service.portalAnswer.value = { _ in SubscriptionPageModelTests.portalPage }
        }
    }

    func details(_ rig: Rig) throws -> SubscriptionDetails {
        guard case .subscription(let details) = rig.page.content else {
            Issue.record("the page shows the plans")
            throw CancellationError()
        }
        return details
    }

    // MARK: what the page shows

    @Test("with no subscription, or one that has ended, the page offers the three plans: Pro, Starter, Plus (FR-007)")
    func choose() {
        #expect(Rig().page.content == .choose)
        let ended = Rig(stored: SubscriptionSnapshot(.cancelled(plan: .plus, endsOn: Fixture.day("2027-01-31"))))
        #expect(ended.page.content == .choose)
        #expect(SubscriptionCopy.planOrder == [.pro, .starter, .plus])
        #expect(SubscriptionCopy.planOrder.map(SubscriptionCopy.choose) == ["Choose Pro", "Choose Starter", "Choose Plus"])
        #expect(SubscriptionCopy.planOrder.map(SubscriptionCopy.price) == ["$100", "$7", "$20"])
    }

    @Test("an active subscription shows its plan and price, the next payment, what it includes and how to cancel (FR-012)")
    func active() throws {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews), paymentMethod: Self.visa))
        let details = try details(rig)
        #expect(details.planLine == "Plus, $20 a month")
        #expect(details.chip == .activeChip && details.chipTone == .done)
        #expect(details.rows == [
            .init(label: .nextPayment, value: "$20.00 on February 15, 2027"),
            .init(label: .includes, value: "Everything in Leverage, and private email support, answered within three business days"),
        ])
        #expect(details.banner == nil)
        #expect(details.methodTitle == "Visa ending in 4242")
        #expect(details.methodDetail == "Expires 12/30")
        #expect(!details.methodDetailIsProblem && !details.updateIsPrimary)
        #expect(details.canChangePlan && details.canCancel)
        #expect(details.endsOn == Self.renews)
        #expect(details.cancelNote == "Cancelling ends your subscription on February 15, 2027, and you are not charged "
            + "again. Your tasks, rules and history stay on this Mac.")
    }

    @Test("while a payment is due, the banner gives the date to update by and Update is the main button (FR-017)")
    func paymentDue() throws {
        let rig = Rig(stored: SubscriptionSnapshot(.paymentDue(Fixture.declined), paymentMethod: Self.visa))
        let details = try details(rig)
        #expect(details.chip == .paymentDueChip && details.chipTone == .stop)
        #expect(SubscriptionCopy.bannerHeading.text == "Your subscription payment didn't go through.")
        #expect(details.banner == "Update your payment method by January 29, 2027. Until then, everything keeps working.")
        #expect(details.rows.first == .init(label: .paymentDue, value: "$20.00, declined on January 15, 2027"))
        #expect(details.methodDetail == "Declined on January 15, 2027")
        #expect(details.methodDetailIsProblem && details.updateIsPrimary)
        #expect(details.canChangePlan && details.canCancel)
        #expect(details.endsOn == nil)
    }

    @Test("a subscription cancelled at a later date says when it ends, with no further payment, and offers no cancel")
    func cancelled() throws {
        let rig = Rig(stored: SubscriptionSnapshot(.cancelled(plan: .pro, endsOn: Self.renews)))
        let details = try details(rig)
        #expect(details.chip == .cancelledChip)
        #expect(details.rows.first == .init(label: .ends, value: "February 15, 2027. No further payment is taken."))
        #expect(!details.canChangePlan && !details.canCancel && details.cancelNote == nil)
        #expect(details.methodTitle == "No payment method on file")
    }

    @Test("the payment method reads Apple Pay, Link, or the card's brand, last four digits and expiry (FR-012, FR-016)")
    func paymentMethods() {
        #expect(SubscriptionCopy.methodTitle(Self.visa) == "Visa ending in 4242")
        #expect(SubscriptionCopy.methodDetail(Self.visa) == "Expires 12/30")
        let wallet = SubscriptionPaymentMethod(kind: .applePay, brand: "mastercard", last4: "4444", expMonth: 1, expYear: 2031)
        #expect(SubscriptionCopy.methodTitle(wallet) == "Apple Pay")
        #expect(SubscriptionCopy.methodDetail(wallet) == "Mastercard ending in 4444")
        #expect(SubscriptionCopy.methodTitle(.init(kind: .link)) == "Link")
        #expect(SubscriptionCopy.methodDetail(.init(kind: .link)) == nil)
        #expect(SubscriptionCopy.methodTitle(.init(kind: .other("sepa_debit"))) == "A payment method kept by Stripe")
        #expect(SubscriptionCopy.methodTitle(.init(kind: .card, brand: "amex")) == "Credit or debit card")
        #expect(SubscriptionCopy.methodTitle(nil) == "No payment method on file")
    }

    @Test("a read keeps the payment method summary on this Mac with the state (FR-016, FR-023)")
    func keepsPaymentMethod() async {
        let rig = Rig()
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews), paymentMethod: Self.visa)
        await rig.subscription.refresh()
        #expect(rig.subscription.paymentMethod == Self.visa)
        #expect(rig.store.stored.value.paymentMethod == Self.visa)
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews), paymentMethod: .init(kind: .link))
        await rig.subscription.refresh()
        #expect(rig.store.saves.value.count == 2, "a new payment method alone is kept too")
    }

    // MARK: choosing and paying (FR-008 to FR-011)

    @Test("Choose opens the sheet naming the plan; Continue to checkout opens Stripe's page and waits")
    func checkout() async {
        let rig = Rig()
        rig.page.choose(.plus)
        #expect(rig.page.sheet == .subscribe(.plus))
        #expect(rig.service.checkouts.value.isEmpty, "nothing opens before Continue to checkout")
        await rig.page.continueToCheckout()
        #expect(rig.service.checkouts.value == [.plus])
        #expect(rig.opened.value == [Self.checkoutPage])
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.page.failure == nil)
    }

    @Test("Cancel on the plan sheet closes it and opens nothing")
    func cancelChoice() {
        let rig = Rig()
        rig.page.choose(.pro)
        rig.page.dismiss()
        #expect(rig.page.sheet == nil)
        #expect(rig.service.checkouts.value.isEmpty && rig.opened.value.isEmpty)
    }

    @Test("pressing Continue to checkout twice starts one Checkout (FR-011)")
    func continueTwice() async throws {
        let rig = Rig()
        let (gate, release) = AsyncStream<Void>.makeStream()
        rig.service.gate.value = gate
        rig.page.choose(.starter)
        let first = Task { await rig.page.continueToCheckout() }
        try #require(await ShellFixtures.eventually { rig.service.checkouts.value.count == 1 })
        #expect(rig.page.isWorking)
        await rig.page.continueToCheckout()
        release.finish()
        await first.value
        #expect(rig.service.checkouts.value == [.starter])
        #expect(rig.opened.value.count == 1)
    }

    @Test("Open checkout again asks the service for the same plan, which reopens the open session")
    func openAgain() async {
        let rig = Rig()
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        await rig.page.openCheckoutAgain()
        #expect(rig.service.checkouts.value == [.plus, .plus])
        #expect(rig.opened.value == [Self.checkoutPage, Self.checkoutPage])
        #expect(rig.page.sheet == .waiting(.plus))
        rig.page.dismiss()
        #expect(rig.page.sheet == .waiting(.plus), "waiting closes only through Cancel")
    }

    @Test("the waiting sheet changes by itself to You're on Plus when the payment goes through (FR-010)")
    func paid() async throws {
        let rig = Rig()
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        let wait = Task { await rig.page.waitForPayment() }
        try #require(await ShellFixtures.eventually { rig.service.reads.value >= 1 })
        #expect(rig.page.sheet == .waiting(.plus))
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews), paymentMethod: Self.visa)
        try #require(await ShellFixtures.eventually { rig.page.sheet == .subscribed(.plus) })
        await wait.value
        #expect(SubscriptionCopy.youreOn(.plus) == "You're on Plus")
        #expect(SubscriptionCopy.subscribedBody(
            .plus, renewsOn: Self.renews, email: ShellFixtures.madeUpEmail, clock: Fixture.clock)
            == "$20 a month. Your next payment is on February 15, 2027. A receipt is on its way to \(ShellFixtures.madeUpEmail).")
        rig.page.dismiss()
        #expect(rig.page.sheet == nil)
        #expect(rig.page.content != .choose)
    }

    @Test("a read when the app comes to the front also moves the waiting sheet")
    func paidOnActivation() async {
        let rig = Rig()
        rig.page.choose(.pro)
        await rig.page.continueToCheckout()
        rig.service.answer(.active(plan: .pro, renewsOn: Self.renews))
        await rig.subscription.refresh()
        rig.page.noteSubscription()
        #expect(rig.page.sheet == .subscribed(.pro))
    }

    @Test("Cancel while waiting expires Checkout and closes the sheet; nothing is charged (FR-010)")
    func cancelWaiting() async {
        let rig = Rig()
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        await rig.page.cancelCheckout()
        #expect(rig.service.cancels.value == 1)
        #expect(rig.page.sheet == nil)
        #expect(rig.page.content == .choose)
    }

    @Test("a payment that won the race with Cancel is kept and shown")
    func cancelRace() async {
        let rig = Rig()
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
        await rig.page.cancelCheckout()
        #expect(rig.page.sheet == .subscribed(.plus))
    }

    @Test("a Cancel that does not reach the service keeps waiting, says so, and can be tried again")
    func cancelFails() async {
        let rig = Rig()
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        rig.service.cancelFailure.value = SubscriptionServiceError.unreachable
        await rig.page.cancelCheckout()
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.page.failure == .unreachable && rig.page.canRetry)
        rig.service.cancelFailure.value = nil
        await rig.page.retry()
        #expect(rig.service.cancels.value == 2)
        #expect(rig.page.sheet == nil && rig.page.failure == nil)
    }

    // MARK: failures of Checkout

    @Test("without billing set up the page says subscriptions aren't available, with nothing to try again")
    func notSetUp() async {
        let rig = Rig()
        rig.service.checkoutAnswer.value = { _ in throw SubscriptionServiceError.notSetUp }
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        #expect(rig.page.failure == .notSetUp)
        #expect(!rig.page.canRetry)
        #expect(rig.page.sheet == .subscribe(.plus))
        #expect(rig.opened.value.isEmpty)
        #expect(SubscriptionCopy.notSetUp.text.contains("keeps working"))
    }

    @Test("when Stripe fails, Try again makes the same Checkout call")
    func stripeFails() async {
        let rig = Rig()
        rig.service.checkoutAnswer.value = { _ in throw SubscriptionServiceError.stripeFailed }
        rig.page.choose(.pro)
        await rig.page.continueToCheckout()
        #expect(rig.page.failure == .stripeFailed && rig.page.canRetry)
        rig.service.checkoutAnswer.value = { SubscriptionCheckout(url: Self.checkoutPage, plan: $0) }
        await rig.page.retry()
        #expect(rig.service.checkouts.value == [.pro, .pro])
        #expect(rig.page.sheet == .waiting(.pro) && rig.page.failure == nil)
    }

    @Test("each refusal reads as the owner's words, and only the passing ones can be tried again", arguments: [
        (SubscriptionServiceError.notSetUp, SubscriptionCopy.notSetUp, false),
        (.stripeFailed, .stripeFailed, true),
        (.signedOut, .signedOut, false),
        (.unreachable, .unreachable, true),
        (.invalidResponse, .invalidResponse, true),
        (.nothingToManage, .nothingToManage, false),
    ])
    func refusals(error: SubscriptionServiceError, copy: SubscriptionCopy, retry: Bool) async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.service.portalAnswer.value = { _ in throw error }
        await rig.page.updatePaymentMethod()
        #expect(rig.page.failure == copy)
        #expect(rig.page.canRetry == retry)
    }

    @Test("a subscription that already exists closes the sheet and reads the subscription again")
    func alreadySubscribed() async {
        let rig = Rig()
        rig.service.checkoutAnswer.value = { _ in throw SubscriptionServiceError.alreadySubscribed }
        rig.service.answer(.active(plan: .starter, renewsOn: Self.renews))
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        #expect(rig.page.sheet == nil)
        #expect(rig.page.failure == .alreadySubscribed)
        #expect(rig.subscription.currentPlan == .starter)
    }

    @Test("a browser that does not open still waits, and says so")
    func browserFails() async {
        let rig = Rig()
        rig.browserWorks.value = false
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.page.failure == .browserFailed && rig.page.canRetry)
    }

    // MARK: Stripe's customer portal (FR-012 to FR-015)

    @Test("Update opens Stripe's page for the payment method; View receipts opens the portal")
    func portal() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        #expect(await rig.page.updatePaymentMethod())
        await rig.page.viewReceipts()
        #expect(rig.service.portals.value == [.paymentMethodUpdate, nil])
        #expect(rig.opened.value == [Self.portalPage, Self.portalPage])
    }

    @Test("Change plan shows the plans with this one marked, and another opens Stripe's plan change (FR-014)")
    func changePlan() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.page.showChangePlan()
        #expect(rig.page.sheet == .changePlan)
        #expect(SubscriptionCopy.yourPlan.text == "Your plan")
        await rig.page.changePlan(to: .plus)
        #expect(rig.service.portals.value.isEmpty, "the plan the owner has is not a change")
        await rig.page.changePlan(to: .pro)
        #expect(rig.service.portals.value == [.subscriptionUpdate])
        #expect(rig.page.sheet == nil)
    }

    @Test("Cancel subscription asks once, with the end date, then opens Stripe's cancellation (FR-015)")
    func cancelSubscription() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.page.askToCancel()
        #expect(rig.page.sheet == .confirmCancel)
        #expect(rig.service.portals.value.isEmpty)
        #expect(SubscriptionCopy.cancelBody(endsOn: Self.renews, clock: Fixture.clock)
            == "Your subscription ends on February 15, 2027. No further payment is taken. "
            + "Your tasks, rules and history stay on this Mac.")
        await rig.page.confirmCancel()
        #expect(rig.service.portals.value == [.subscriptionCancel])
        #expect(rig.page.sheet == nil)
    }

    @Test("Keep subscription closes the question and cancels nothing")
    func keepSubscription() {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.page.askToCancel()
        rig.page.dismiss()
        #expect(rig.page.sheet == nil)
        #expect(rig.service.portals.value.isEmpty)
    }

    @Test("a portal page that did not open keeps the sheet open with the reason")
    func portalFailsInSheet() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.service.portalAnswer.value = { _ in throw SubscriptionServiceError.stripeFailed }
        rig.page.askToCancel()
        await rig.page.confirmCancel()
        #expect(rig.page.sheet == .confirmCancel)
        #expect(rig.page.failure == .stripeFailed)
    }

    // MARK: the account menu and Needs you (FR-002, FR-018)

    @Test("the account menu's Subscription opens the page and marks the row")
    func menuOpensPage() async throws {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        try rig.runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        let model = rig.makeModel()
        await model.launch()
        let context = try #require(model.screens)
        AccountMenu.perform(
            .subscription, openSubscription: { context.navigator.show(.subscription) }, openSettings: {},
            signOut: {})
        #expect(context.navigator.place == .subscription)
    }

    @Test("Needs you's Update payment method opens the Subscription page with the reason when Stripe's page cannot open")
    func needsYouUpdateFails() async throws {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        rig.runtime.fakeSubscriptionStore.stored.value = SubscriptionSnapshot(.paymentDue(Fixture.declined))
        try rig.runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        let model = rig.makeModel()
        await model.launch()
        let context = try #require(model.screens)
        // The fake service has no portal page to give, so no browser opens.
        await context.updateSubscriptionPaymentMethod()
        #expect(rig.runtime.fakeSubscriptionService.portals.value == [.paymentMethodUpdate])
        #expect(context.navigator.place == .subscription)
        #expect(context.subscriptionPage.failure == .notSetUp)
    }

    @Test("the Needs you item's two buttons open Stripe's payment page and the Subscription page (FR-018)")
    func needsYouChoices() async {
        let rig = Rig(stored: SubscriptionSnapshot(.paymentDue(Fixture.declined)))
        let navigator = Navigator()
        let needs = NeedsYouModel(
            api: FakeOwnerAPI(), noteRead: { _ in }, openTask: { _, _ in },
            localRows: { rig.subscription.needsYouRows },
            openPaymentUpdate: { Task { await rig.page.updatePaymentMethod() } },
            openSubscription: { navigator.show(.subscription) })
        await needs.perform(.openSubscription, on: SubscriptionModel.itemID)
        #expect(navigator.place == .subscription)
        await needs.perform(.updatePaymentMethod, on: SubscriptionModel.itemID)
        #expect(await ShellFixtures.eventually { rig.opened.value == [Self.portalPage] })
        #expect(rig.service.portals.value == [.paymentMethodUpdate])
    }

    @Test("no word of the subscription calls it an account (FR-025)")
    func noAccount() {
        for text in SubscriptionCopy.allTexts {
            #expect(!text.lowercased().contains("account"), "\(text)")
        }
    }
}
