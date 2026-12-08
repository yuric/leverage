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

    nonisolated static let renews = Fixture.day("2027-02-15")
    nonisolated static let checkoutPage = URL(string: "https://checkout.stripe.com/c/pay/cs_test_made_up")!
    nonisolated static let portalPage = URL(string: "https://billing.stripe.com/p/session/test_made_up")!
    nonisolated static let receiptPage = URL(string: "https://invoice.stripe.com/i/made_up_2")!
    static let receipts = [
        SubscriptionReceipt(
            id: "in_made_up_1", paidOn: Fixture.day("2026-12-15"), amountCents: 2000, currency: "usd", plan: .plus,
            url: URL(string: "https://invoice.stripe.com/i/made_up_1")!),
        SubscriptionReceipt(
            id: "in_made_up_2", paidOn: Fixture.day("2027-01-15"), amountCents: 2163, currency: "usd", plan: .plus,
            url: receiptPage),
        SubscriptionReceipt(
            id: "in_made_up_0", paidOn: Fixture.day("2026-11-15"), amountCents: 700, currency: "usd", plan: nil,
            url: URL(string: "https://invoice.stripe.com/i/made_up_0")!),
    ]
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
        /// How many times the service's refusal of the session reached the app.
        let signedOut = Locked(0)
        /// Whether the session the page was made for is still the app's.
        let sessionIsCurrent = Locked(true)

        let plansStore: FakeSubscriptionPlansStore

        @MainActor
        init(
            stored: SubscriptionSnapshot = .none, plans: [SubscriptionPlanDetails]? = Fixture.plans,
            clock: SubscriptionClock = Fixture.clock
        ) {
            store = FakeSubscriptionStore(stored: stored)
            plansStore = FakeSubscriptionPlansStore(stored: plans)
            let signedOut = signedOut
            let sessionIsCurrent = sessionIsCurrent
            subscription = SubscriptionModel(
                store: store, plansStore: plansStore, service: service, notifier: FakeNotifier(), clock: clock,
                account: FakeSubscriptionStore.account, sessionIsCurrent: { sessionIsCurrent.value },
                onSignedOut: { signedOut.value += 1 })
            let opened = opened
            let browserWorks = browserWorks
            page = SubscriptionPageModel(
                subscription: subscription, service: service,
                openURL: { url in
                    opened.update { $0.append(url) }
                    return browserWorks.value
                },
                pollInterval: .milliseconds(10))
            service.checkoutAnswer.value = {
                SubscriptionCheckout(url: SubscriptionPageModelTests.checkoutPage, plan: $0, attempt: SubscriptionPageModelTests.madeUpAttempt)
            }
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

    @Test("with no subscription, or one that has ended, the page offers the service's plans in its order (FR-007)")
    func choose() {
        #expect(Rig().page.content == .choose)
        let ended = Rig(stored: SubscriptionSnapshot(.cancelled(plan: .plus, endsOn: Fixture.day("2027-01-31"))))
        #expect(ended.page.content == .choose)
        let rig = Rig()
        let plans = rig.page.offeredPlans
        #expect(plans.map(\.key) == ["pro", "starter", "plus"])
        #expect(plans.map { SubscriptionCopy.choose($0.plan, plans: plans) } == ["Choose Pro", "Choose Starter", "Choose Plus"])
        #expect(plans.map { SubscriptionCopy.price($0, clock: Fixture.clock) } == ["$100", "$7", "$20"])
    }

    @Test("monthly prices use the catalog's units and display cents only for fractional amounts")
    func priceFormat() throws {
        func plan(_ units: String, amount: Int, currency: String) throws -> SubscriptionPlanDetails {
            let json = """
                {"key":"x","name":"X","amount_cents":\(amount),"currency":"\(currency)","interval":"month"\(units)}
                """
            return try JSONDecoder().decode(SubscriptionPlanDetails.self, from: Data(json.utf8))
        }
        let hundred = #","minor_units_per_major":100"#
        let one = #","minor_units_per_major":1"#
        #expect(SubscriptionCopy.price(try plan(hundred, amount: 2000, currency: "usd"), clock: Fixture.clock) == "$20")
        #expect(SubscriptionCopy.price(try plan(hundred, amount: 750, currency: "usd"), clock: Fixture.clock) == "$7.50")
        #expect(SubscriptionCopy.price(try plan("", amount: 900, currency: "eur"), clock: Fixture.clock) == "€9")
        #expect(SubscriptionCopy.price(try plan("", amount: 10000, currency: "usd"), clock: Fixture.clock) == "$100")
        let yen = try plan(one, amount: 750, currency: "jpy")
        #expect(SubscriptionCopy.price(yen, clock: Fixture.clock) == "¥750")
        #expect(SubscriptionCopy.price(try plan("", amount: 750, currency: "jpy"), clock: Fixture.clock) == "¥750")
        #expect(SubscriptionCopy.nextPaymentLine(yen.plan, plans: [yen], payment: nil, on: Self.renews, clock: Fixture.clock)
            == "¥750 on February 15, 2027")
        #expect(SubscriptionCopy.price(try plan(one, amount: 750, currency: "usd"), clock: Fixture.clock) == "$750")
    }

    @Test("the plans come from the service: a changed list shows at once, is kept, and retired plans are not offered")
    func plansFromService() async {
        let rig = Rig()
        let list = [
            SubscriptionPlanDetails(key: "team", name: "Team", amountCents: 750, includes: ["All of it"], support: "Chat"),
            SubscriptionPlanDetails(key: "old", name: "Old", amountCents: 100, offered: false),
        ]
        rig.service.answerPlans(list)
        await rig.page.loadPlans()
        #expect(rig.subscription.plans == list)
        #expect(rig.page.offeredPlans.map(\.key) == ["team"])
        #expect(rig.plansStore.stored.value == SubscriptionPlanList(plans: list))
        #expect(!rig.page.plansUnreadable)
        #expect(SubscriptionCopy.planWithPrice(SubscriptionPlan(key: "team"), plans: list, clock: Fixture.clock) == "Team, $7.50 a month")
        #expect(SubscriptionCopy.planWithPrice(SubscriptionPlan(key: "gone"), plans: list, clock: Fixture.clock) == "Gone")
    }

    @Test("a plans read that fails keeps the list from before and shows no failure")
    func plansFailureWithCache() async {
        let rig = Rig()
        rig.service.plansAnswer.value = .failure(SubscriptionServiceError.unreachable)
        await rig.page.loadPlans()
        #expect(rig.page.offeredPlans.map(\.key) == ["pro", "starter", "plus"])
        #expect(!rig.page.plansUnreadable)
        #expect(rig.plansStore.saves.value.isEmpty)
    }

    @Test("with no list at all and a failed read, the page says the plans could not be read, and Try again reads them")
    func plansFailureWithoutCache() async {
        let rig = Rig(plans: nil)
        #expect(rig.page.offeredPlans.isEmpty)
        #expect(!rig.page.plansUnreadable, "not before a read has finished")
        rig.service.plansAnswer.value = .failure(SubscriptionServiceError.unreachable)
        await rig.page.loadPlans()
        #expect(rig.page.plansUnreadable)
        #expect(!rig.page.hasNoService, "a service that could not be reached is not a build with none")
        #expect(SubscriptionCopy.plansUnreadable.text == "The plans could not be read. Check your connection and try again.")
        rig.service.answerPlans(FakeSubscriptionService.samplePlans)
        await rig.page.loadPlans()
        #expect(!rig.page.plansUnreadable)
        #expect(rig.page.offeredPlans.count == 3)
        #expect(rig.service.planReads.value == 2)
    }

    @Test("a plan list kept on this Mac is shown by a new model before the service is read")
    func plansKeptAcrossLaunches() {
        let plansStore = FakeSubscriptionPlansStore(stored: Fixture.plans)
        let model = SubscriptionModel(
            store: FakeSubscriptionStore(), plansStore: plansStore, service: FakeSubscriptionService(),
            notifier: FakeNotifier(), clock: Fixture.clock, account: FakeSubscriptionStore.account)
        #expect(model.plans == Fixture.plans)
    }

    @Test("Change plan lists only the offered plans, with the current one marked")
    func changePlanOffersOfferedOnly() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        var list = FakeSubscriptionService.samplePlans
        list.append(SubscriptionPlanDetails(key: "legacy", name: "Legacy", amountCents: 500, offered: false))
        rig.service.answerPlans(list)
        await rig.page.loadPlans()
        rig.page.showChangePlan()
        #expect(rig.page.sheet == .changePlan)
        #expect(rig.page.offeredPlans.map(\.key) == ["pro", "starter", "plus"])
        #expect(rig.subscription.currentPlan == .plus)
        #expect(rig.subscription.plans.count == 4)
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

    @Test("the next payment shows the amount Stripe will charge when the service reports it (FR-012)")
    func nextPaymentAmount() throws {
        let charged = Rig(stored: SubscriptionSnapshot(
            .active(plan: .plus, renewsOn: Self.renews),
            nextPayment: SubscriptionNextPayment(amountCents: 2163, currency: "usd")))
        #expect(try details(charged).rows.first == .init(label: .nextPayment, value: "$21.63 on February 15, 2027"))
        let credited = Rig(stored: SubscriptionSnapshot(
            .active(plan: .pro, renewsOn: Self.renews),
            nextPayment: SubscriptionNextPayment(amountCents: 0, currency: "usd")))
        #expect(try details(credited).rows.first == .init(label: .nextPayment, value: "$0.00 on February 15, 2027"))
        let other = Rig(stored: SubscriptionSnapshot(
            .active(plan: .plus, renewsOn: Self.renews),
            nextPayment: SubscriptionNextPayment(amountCents: 1999, currency: "eur")))
        #expect(try details(other).rows.first == .init(label: .nextPayment, value: "€19.99 on February 15, 2027"),
                "an amount in another currency is shown in that currency")
    }

    @Test("while a payment is due, the cancel note gives the end of the paid period when the service reports it (FR-015)")
    func paymentDuePeriodEnd() throws {
        let due = SubscriptionPaymentDue(
            plan: .plus, amountCents: 2000, declinedOn: Fixture.day("2027-01-15"), payBy: Fixture.day("2027-01-29"),
            periodEndsOn: Self.renews)
        let rig = Rig(stored: SubscriptionSnapshot(.paymentDue(due)))
        let details = try details(rig)
        #expect(details.endsOn == Self.renews)
        #expect(details.cancelNote == "Cancelling ends your subscription on February 15, 2027, and you are not charged "
            + "again. Your tasks, rules and history stay on this Mac.")
        let without = try self.details(Rig(stored: SubscriptionSnapshot(.paymentDue(Fixture.declined))))
        #expect(without.cancelNote?.hasPrefix("Cancelling ends your subscription at the end of the period you paid for") == true)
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
        #expect(SubscriptionCopy.youreOn(.plus, plans: Fixture.plans) == "You're on Plus")
        #expect(SubscriptionCopy.subscribedBody(
            .plus, plans: Fixture.plans, renewsOn: Self.renews, email: ShellFixtures.madeUpEmail, clock: Fixture.clock)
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

    // MARK: the end of a waiting sheet (FR-010)

    /// A clock whose time the test moves: the sheet must not care what it says.
    @MainActor
    final class MovableClock {
        let time: Locked<Date>
        let clock: SubscriptionClock
        init(_ start: Date) {
            let time = Locked(start)
            self.time = time
            clock = SubscriptionClock(
                now: { time.value }, calendar: Fixture.clock.calendar, locale: Fixture.clock.locale)
        }
    }

    nonisolated static let madeUpAttempt = "00000000-0000-4000-8000-000000000001"
    nonisolated static let opened = Fixture.day("2027-02-01")
    nonisolated static let expires = opened.addingTimeInterval(1800)

    /// The Checkout a page waits on: Plus, expiring 30 minutes after it opened.
    nonisolated static func plusCheckout(expiring: Date = expires) -> SubscriptionCheckout {
        SubscriptionCheckout(url: checkoutPage, plan: .plus, expiresAt: expiring, attempt: madeUpAttempt)
    }

    /// A page waiting on `plusCheckout()`, whose Mac clock reads `opened`.
    func waitingRig() async -> (Rig, MovableClock) {
        let moving = MovableClock(Self.opened)
        let rig = Rig(clock: moving.clock)
        rig.service.checkoutAnswer.value = { _ in Self.plusCheckout() }
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        return (rig, moving)
    }

    /// Answers the status of `plusCheckout()` alone; any other Checkout is open.
    func answerStatus(_ rig: Rig, _ status: SubscriptionCheckoutStatus?) {
        rig.service.checkoutStatusAnswer.value = { $0 == Self.plusCheckout() ? status : .open }
    }

    @Test("the poll reads the Checkout it opened and closes the sheet once the service says it expired unpaid")
    func waitingEndsWhenExpired() async throws {
        let (rig, _) = await waitingRig()
        answerStatus(rig, .open)
        let wait = Task { await rig.page.waitForPayment() }
        try #require(await ShellFixtures.eventually { rig.service.checkoutStatusReads.value.count >= 2 })
        #expect(rig.page.sheet == .waiting(.plus))
        answerStatus(rig, .expired)
        try #require(await ShellFixtures.eventually { rig.page.sheet == nil })
        await wait.value
        #expect(rig.page.content == .choose)
        #expect(rig.page.failure == nil && !rig.page.canRetry)
        #expect(rig.service.checkoutStatusReads.value.allSatisfy { $0 == Self.plusCheckout() })
        #expect(rig.service.cancels.value == 0, "the app never ends a Checkout on its own")
    }

    @Test("a Checkout the service cannot name keeps the sheet waiting, and a payment made in it is still confirmed")
    func unknownCheckoutKeepsWaiting() async {
        let (rig, _) = await waitingRig()
        answerStatus(rig, nil)
        for _ in 0..<3 {
            await rig.page.checkWaiting()
            #expect(rig.page.sheet == .waiting(.plus), "only a definite expiry closes the sheet")
        }
        #expect(rig.page.failure == nil)
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == .subscribed(.plus))
        #expect(rig.service.cancels.value == 0)
    }

    @Test("a payment made just before the expiry whose webhook is slow is waited for, then confirmed")
    func paidJustBeforeExpiryWithSlowWebhook() async {
        let (rig, moving) = await waitingRig()
        moving.time.value = Self.expires.addingTimeInterval(60)
        answerStatus(rig, .complete)
        for _ in 0..<3 {
            await rig.page.checkWaiting()
            #expect(rig.page.sheet == .waiting(.plus), "paid, but the subscription is not there yet")
        }
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == .subscribed(.plus))
        #expect(rig.service.cancels.value == 0)
    }

    @Test("an expired Checkout closes the sheet only after a subscription read that worked shows no plan")
    func closesOnlyOnAReadThatWorked() async {
        let (rig, _) = await waitingRig()
        answerStatus(rig, .expired)
        rig.service.answer.value = .failure(SubscriptionServiceError.unreachable)
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.page.failure == nil, "an unknown outcome is waited out quietly")
        rig.service.answer(.none)
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == nil)
    }

    @Test("when the Checkout's status cannot be read, the sheet keeps waiting with nothing said")
    func unreadableStatusKeepsWaiting() async {
        let (rig, _) = await waitingRig()
        rig.service.checkoutStatusAnswer.value = { _ in throw SubscriptionServiceError.stripeFailed }
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.page.failure == nil && !rig.page.canRetry)
        #expect(rig.service.cancels.value == 0)
    }

    @Test("a Mac clock far past the expiry changes nothing while the service says the Checkout is open")
    func macClockAhead() async {
        let (rig, moving) = await waitingRig()
        moving.time.value = Self.expires.addingTimeInterval(86_400)
        answerStatus(rig, .open)
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.service.cancels.value == 0)
        #expect(rig.service.checkoutStatusReads.value == [Self.plusCheckout()])
    }

    @Test("a Mac clock still before the expiry does not hold the sheet once the service says it expired")
    func macClockBehind() async {
        let (rig, moving) = await waitingRig()
        moving.time.value = Self.opened.addingTimeInterval(-86_400)
        answerStatus(rig, .expired)
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == nil)
        #expect(rig.service.cancels.value == 0)
    }

    @Test("a newer Checkout opened elsewhere is never ended: this sheet closes on its own replaced one")
    func newerCheckoutElsewhere() async {
        let (rig, _) = await waitingRig()
        // Another window opened Pro: the service expired the Plus Checkout and Pro is open.
        answerStatus(rig, .expired)
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == nil)
        #expect(rig.service.cancels.value == 0)
        #expect(rig.service.checkoutStatusReads.value == [Self.plusCheckout()], "only its own Checkout is asked about")
    }

    @Test("a newer Checkout paid elsewhere shows its plan on the waiting sheet")
    func newerCheckoutPaidElsewhere() async {
        let (rig, _) = await waitingRig()
        answerStatus(rig, .expired)
        rig.service.answer(.active(plan: .pro, renewsOn: Self.renews))
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == .subscribed(.pro))
        #expect(rig.service.cancels.value == 0)
    }

    /// Two Plus Checkouts that share an expiry to the second, told apart
    /// only by the service's attempt id.
    nonisolated static func attempt(_ id: String) -> SubscriptionCheckout {
        SubscriptionCheckout(url: checkoutPage, plan: .plus, expiresAt: expires, attempt: id)
    }

    @Test("a sheet whose Checkout a newer one of the same plan and expiry replaced reads its own attempt and closes")
    func tiedCheckoutReplaced() async throws {
        let rig = Rig()
        rig.service.checkoutAnswer.value = { _ in Self.attempt("7") }
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        // Another window opened Plus again after this one's Checkout ended:
        // attempt 8 is open with the same plan and expiry, 7 is expired.
        rig.service.checkoutStatusAnswer.value = { $0.attempt == "7" ? .expired : .open }
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == nil)
        #expect(rig.service.checkoutStatusReads.value == [Self.attempt("7")])
        #expect(rig.service.cancels.value == 0)
    }

    @Test("Cancel names the sheet's own Checkout attempt, and the one reopened after Open checkout again")
    func cancelNamesItsAttempt() async {
        let rig = Rig()
        rig.service.checkoutAnswer.value = { _ in Self.attempt("7") }
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        await rig.page.cancelCheckout()
        #expect(rig.page.sheet == nil)

        rig.service.checkoutAnswer.value = { _ in Self.attempt("9") }
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        rig.service.checkoutAnswer.value = { _ in Self.attempt("10") }
        await rig.page.openCheckoutAgain()
        await rig.page.cancelCheckout()
        #expect(rig.service.cancelled.value == [Self.attempt("7"), Self.attempt("10")])
    }

    @Test("Cancel answered complete keeps the sheet waiting for the plan, which the next poll confirms")
    func cancelAnsweredComplete() async throws {
        let rig = Rig()
        rig.service.checkoutAnswer.value = { _ in Self.attempt("7") }
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        rig.service.cancelAnswer.value = .complete
        rig.service.checkoutStatusAnswer.value = { _ in .complete }
        rig.service.answer.value = .failure(SubscriptionServiceError.unreachable)
        await rig.page.cancelCheckout()
        #expect(rig.page.sheet == .waiting(.plus), "paid, so not closed, though the read after it failed")
        #expect(rig.page.failure == nil && !rig.page.canRetry)
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
        let wait = Task { await rig.page.waitForPayment() }
        try #require(await ShellFixtures.eventually { rig.page.sheet == .subscribed(.plus) })
        await wait.value
    }

    @Test("Cancel of a Checkout an older service named no attempt for is not confirmed, sends nothing, and the sheet ends at expiry; the other Mac's Checkout stays")
    func cancelWithoutAttemptTwoMacs() async {
        // Mac A, against an older service, opened Plus with no attempt id;
        // Mac B then opened Pro, replacing it.
        let macA = Rig()
        let unnamed = SubscriptionCheckout(url: Self.checkoutPage, plan: .plus, expiresAt: Self.expires)
        macA.service.checkoutAnswer.value = { _ in unnamed }
        macA.page.choose(.plus)
        await macA.page.continueToCheckout()
        let macB = Rig()
        macB.page.choose(.pro)
        await macB.page.continueToCheckout()

        await macA.page.cancelCheckout()
        #expect(macA.service.cancels.value == 0, "nothing that could end Mac B's Checkout is sent")
        #expect(macA.page.sheet == .waiting(.plus))
        #expect(macA.page.failure == .invalidResponse && macA.page.canRetry)

        macA.service.checkoutStatusAnswer.value = { $0 == unnamed ? .expired : .open }
        await macA.page.checkWaiting()
        #expect(macA.page.sheet == nil, "A's own Checkout ended, read by its plan and expiry")
        #expect(macB.page.sheet == .waiting(.pro))
        #expect(macB.service.cancels.value == 0)
    }

    @Test("a Checkout confirmed paid whose plan is not showing yet can be closed with Done, and the subscription is read again")
    func paidDelayedWebhookDismissible() async {
        let rig = Rig()
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        #expect(!rig.page.checkoutPaid)
        rig.page.dismiss()
        #expect(rig.page.sheet == .waiting(.plus), "an unpaid Checkout closes only through Cancel")
        rig.service.cancelAnswer.value = .complete
        await rig.page.cancelCheckout()
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.page.checkoutPaid)
        let reads = rig.service.reads.value
        await rig.page.checkWaiting()
        #expect(rig.service.reads.value > reads, "the subscription is still read while the sheet is up")
        rig.page.dismiss()
        #expect(rig.page.sheet == nil)
        #expect(!rig.page.checkoutPaid)
    }

    @Test("a Checkout the poll finds paid while the subscription has already ended can be closed with Done")
    func paidButEndedDismissible() async {
        let rig = Rig()
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        // The service answers none for a subscription that has ended.
        rig.service.answer(.none)
        rig.service.checkoutStatusAnswer.value = { _ in .complete }
        for _ in 0..<3 { await rig.page.checkWaiting() }
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.page.checkoutPaid)
        rig.page.dismiss()
        #expect(rig.page.sheet == nil)
    }

    @Test("Cancel the service cannot confirm keeps the sheet waiting, with the failure and Try again")
    func cancelUnconfirmed() async {
        let rig = Rig()
        rig.service.checkoutAnswer.value = { _ in Self.attempt("7") }
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        rig.service.cancelFailure.value = SubscriptionServiceError.invalidResponse
        await rig.page.cancelCheckout()
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.page.failure == .invalidResponse && rig.page.canRetry)
        #expect(rig.service.cancelled.value == [Self.attempt("7")])
        rig.service.cancelFailure.value = nil
        await rig.page.retry()
        #expect(rig.page.sheet == nil)
        #expect(rig.service.cancelled.value == [Self.attempt("7"), Self.attempt("7")])
    }

    @Test("Cancel answered open, which the service never confirms as ended, is not taken for an expiry")
    func cancelAnsweredOpen() async {
        let rig = Rig()
        rig.service.checkoutAnswer.value = { _ in Self.attempt("7") }
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        rig.service.cancelAnswer.value = .open
        await rig.page.cancelCheckout()
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.page.failure == .invalidResponse && rig.page.canRetry)
    }

    @Test("a Checkout with an attempt id and no expiry is still read, and closes once it expired")
    func attemptWithoutExpiry() async {
        let rig = Rig()
        let checkout = SubscriptionCheckout(url: Self.checkoutPage, plan: .plus, attempt: "7")
        rig.service.checkoutAnswer.value = { _ in checkout }
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        rig.service.checkoutStatusAnswer.value = { _ in .expired }
        await rig.page.checkWaiting()
        #expect(rig.service.checkoutStatusReads.value == [checkout])
        #expect(rig.page.sheet == nil)
    }

    @Test("Open checkout again while a status read is under way: the answer about the earlier Checkout is set aside")
    func reopenedDuringStatusRead() async throws {
        let (rig, _) = await waitingRig()
        let later = Self.plusCheckout(expiring: Self.expires.addingTimeInterval(3600))
        let (gate, release) = AsyncStream<Void>.makeStream()
        rig.service.checkoutStatusGate.value = gate
        answerStatus(rig, .expired)
        let check = Task { await rig.page.checkWaiting() }
        try #require(await ShellFixtures.eventually { rig.service.checkoutStatusReads.value.count == 1 })
        rig.service.checkoutAnswer.value = { _ in later }
        await rig.page.openCheckoutAgain()
        release.finish()
        await check.value
        #expect(rig.page.sheet == .waiting(.plus))
        rig.service.checkoutStatusGate.value = nil
        await rig.page.checkWaiting()
        #expect(rig.service.checkoutStatusReads.value.last == later, "the poll now asks about the Checkout reopened")
        #expect(rig.page.sheet == .waiting(.plus))
    }

    @Test("a Cancel under way when the Checkout expires is not overtaken; its failure goes once the poll closes the sheet")
    func cancelAcrossExpiry() async throws {
        let (rig, _) = await waitingRig()
        let (gate, release) = AsyncStream<Void>.makeStream()
        rig.service.cancelGate.value = gate
        rig.service.cancelFailure.value = SubscriptionServiceError.unreachable
        answerStatus(rig, .expired)
        let cancel = Task { await rig.page.cancelCheckout() }
        try #require(await ShellFixtures.eventually { rig.service.cancels.value == 1 })
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == .waiting(.plus), "the poll leaves the sheet to the Cancel under way")
        #expect(rig.service.checkoutStatusReads.value.isEmpty)
        release.finish()
        await cancel.value
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.page.failure == .unreachable && rig.page.canRetry)
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == nil)
        #expect(rig.page.failure == nil && !rig.page.canRetry, "no Try again is left for a sheet that is gone")
        #expect(rig.service.cancels.value == 1)
    }

    @Test("a poll under way when Cancel is pressed finds the payment; the Cancel's later failure leaves no Try again")
    func pollFindsPaymentDuringCancel() async throws {
        let (rig, _) = await waitingRig()
        let (readGate, releaseRead) = AsyncStream<Void>.makeStream()
        rig.service.readGate.value = readGate
        let check = Task { await rig.page.checkWaiting() }
        try #require(await ShellFixtures.eventually { rig.service.reads.value == 1 })
        let (cancelGate, releaseCancel) = AsyncStream<Void>.makeStream()
        rig.service.cancelGate.value = cancelGate
        rig.service.cancelFailure.value = SubscriptionServiceError.unreachable
        let cancel = Task { await rig.page.cancelCheckout() }
        try #require(await ShellFixtures.eventually { rig.service.cancels.value == 1 })
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
        releaseRead.finish()
        await check.value
        #expect(rig.page.sheet == .subscribed(.plus))
        releaseCancel.finish()
        await cancel.value
        #expect(rig.page.sheet == .subscribed(.plus))
        #expect(rig.page.failure == nil && !rig.page.canRetry, "no Try again on the paid sheet")
    }

    @Test("the payment shown when the app comes to the front during a Cancel is kept, and the Cancel's failure dropped")
    func foregroundFindsPaymentDuringCancel() async throws {
        let (rig, _) = await waitingRig()
        let (cancelGate, releaseCancel) = AsyncStream<Void>.makeStream()
        rig.service.cancelGate.value = cancelGate
        rig.service.cancelFailure.value = SubscriptionServiceError.unreachable
        let cancel = Task { await rig.page.cancelCheckout() }
        try #require(await ShellFixtures.eventually { rig.service.cancels.value == 1 })
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
        await rig.subscription.refresh()
        rig.page.noteSubscription()
        #expect(rig.page.sheet == .subscribed(.plus))
        releaseCancel.finish()
        await cancel.value
        #expect(rig.page.sheet == .subscribed(.plus))
        #expect(rig.page.failure == nil && !rig.page.canRetry)
    }

    @Test("a Cancel that failed is forgotten when the next poll finds the payment")
    func cancelFailedThenPaid() async {
        let (rig, _) = await waitingRig()
        rig.service.cancelFailure.value = SubscriptionServiceError.unreachable
        await rig.page.cancelCheckout()
        #expect(rig.page.failure == .unreachable && rig.page.canRetry)
        answerStatus(rig, .complete)
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == .subscribed(.plus))
        #expect(rig.page.failure == nil && !rig.page.canRetry)
    }

    @Test("signed out while waiting: the read is refused, the sheet waits with nothing said and nothing ended, and nothing more is sent")
    func signedOutWhileWaiting() async throws {
        let (rig, _) = await waitingRig()
        rig.service.answer.value = .failure(SubscriptionServiceError.signedOut)
        rig.service.checkoutStatusAnswer.value = { _ in throw SubscriptionServiceError.signedOut }
        let before = rig.service.reads.value + rig.service.checkoutStatusReads.value.count
        let wait = Task { await rig.page.waitForPayment() }
        try #require(await ShellFixtures.eventually {
            rig.service.reads.value + rig.service.checkoutStatusReads.value.count > before
        })
        let sent = (rig.service.reads.value, rig.service.checkoutStatusReads.value.count)
        // Many poll intervals pass: a session that ended sends no read.
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.service.reads.value == sent.0)
        #expect(rig.service.checkoutStatusReads.value.count == sent.1)
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.page.failure == nil)
        #expect(rig.service.cancels.value == 0)
        wait.cancel()
        await wait.value
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.service.cancels.value == 0)
    }

    @Test("a Checkout the service gave no attempt id and no expiry cannot be named, so the sheet waits for the payment")
    func noExpiryKeepsWaiting() async {
        let rig = Rig()
        rig.service.checkoutAnswer.value = { SubscriptionCheckout(url: Self.checkoutPage, plan: $0) }
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.service.checkoutStatusReads.value.isEmpty)
        #expect(rig.service.cancels.value == 0)
    }

    @Test("a new page after a restart does not wait for an earlier Checkout")
    func restartDoesNotResurrectTheWait() async {
        let (rig, moving) = await waitingRig()
        #expect(rig.page.sheet == .waiting(.plus))
        let relaunched = Rig(stored: rig.store.stored.value, clock: moving.clock)
        #expect(relaunched.page.sheet == nil, "the wait is kept in memory only")
        #expect(relaunched.page.content == .choose)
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

    /// Each of the page's own calls, refused by the service as signed out.
    enum SignedOutCall: String, CaseIterable, Sendable {
        case checkout, portal, changePlan, cancelSubscription, receipts, cancelCheckout, review, confirm, managementRead
    }

    @Test("an action the service refuses as signed out hides the kept plan and reaches the app once",
          arguments: SignedOutCall.allCases)
    func signedOutAction(call: SignedOutCall) async throws {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews), paymentMethod: Self.visa))
        #expect(rig.subscription.currentPlan == .plus)
        switch call {
        case .checkout:
            rig.service.checkoutAnswer.value = { _ in throw SubscriptionServiceError.signedOut }
            rig.page.choose(.pro)
            await rig.page.continueToCheckout()
            #expect(rig.page.failure == .signedOut)
        case .portal:
            rig.service.portalAnswer.value = { _ in throw SubscriptionServiceError.signedOut }
            await rig.page.updatePaymentMethod()
            #expect(rig.page.failure == .signedOut)
        case .changePlan:
            rig.service.planChangeAnswer.value = { _ in throw SubscriptionServiceError.signedOut }
            rig.page.showChangePlan()
            await rig.page.changePlan(to: .pro)
            #expect(rig.page.failure == .signedOut)
        case .cancelSubscription:
            rig.service.cancelSubscriptionAnswer.value = { throw SubscriptionServiceError.signedOut }
            rig.page.askToCancel()
            await rig.page.confirmCancel()
            #expect(rig.page.failure == .signedOut)
        case .review:
            rig.service.reviewAnswer.value = { _, _ in throw SubscriptionServiceError.signedOut }
            await rig.page.review(.resume)
            #expect(rig.page.failure == .signedOut)
        case .confirm:
            let terms = try Self.resumeReview()
            rig.service.reviewAnswer.value = { _, _ in terms }
            await rig.page.review(.resume)
            rig.service.confirmAnswer.value = { _ in throw SubscriptionServiceError.signedOut }
            await rig.page.confirmReview()
            #expect(rig.page.failure == .signedOut)
        case .managementRead:
            rig.service.answer.value = .failure(SubscriptionServiceError.signedOut)
            await rig.page.reviewCancellation()
            #expect(rig.page.failure == .signedOut)
            #expect(rig.page.sheet == nil)
        case .receipts:
            rig.service.receiptsAnswer.value = .failure(SubscriptionServiceError.signedOut)
            await rig.page.loadReceipts()
        case .cancelCheckout:
            rig.page.choose(.pro)
            rig.service.checkoutAnswer.value = {
                SubscriptionCheckout(url: Self.checkoutPage, plan: $0, attempt: Self.madeUpAttempt)
            }
            await rig.page.continueToCheckout()
            rig.service.cancelFailure.value = SubscriptionServiceError.signedOut
            await rig.page.cancelCheckout()
            #expect(rig.page.failure == .signedOut)
        }
        #expect(!rig.page.canRetry)
        #expect(rig.subscription.currentPlan == nil)
        #expect(rig.page.content == .choose)
        #expect(rig.store.saves.value.isEmpty, "the kept subscription is hidden, not deleted")
        #expect(rig.store.stored.value.state.plan == .plus)
        #expect(rig.signedOut.value == 1)
    }

    @Test("a plan change answered after a refusal elsewhere ended the session is neither shown nor kept")
    func planChangeAfterRefusal() async throws {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        let (gate, release) = AsyncStream<Void>.makeStream()
        rig.service.gate.value = gate
        rig.service.planChangeAnswer.value = { SubscriptionSnapshot(.active(plan: $0, renewsOn: Self.renews)) }
        rig.page.showChangePlan()
        let change = Task { await rig.page.changePlan(to: .pro) }
        try #require(await ShellFixtures.eventually { rig.service.planChanges.value == [.pro] })
        rig.service.answer.value = .failure(SubscriptionServiceError.signedOut)
        await rig.subscription.refresh()
        #expect(rig.signedOut.value == 1)
        release.finish()
        await change.value
        #expect(rig.subscription.currentPlan == nil)
        #expect(rig.store.saves.value.isEmpty)
        #expect(rig.store.stored.value.state.plan == .plus)
    }

    @Test("Checkout and the portal answered after the session ended open nothing in the browser")
    func pagesAfterSessionEnded() async throws {
        for call in ["checkout", "portal"] {
            let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
            let (gate, release) = AsyncStream<Void>.makeStream()
            rig.service.gate.value = gate
            let task: Task<Void, Never>
            if call == "checkout" {
                rig.page.choose(.pro)
                task = Task { await rig.page.continueToCheckout() }
                try #require(await ShellFixtures.eventually { rig.service.checkouts.value == [.pro] })
            } else {
                task = Task { await rig.page.updatePaymentMethod() }
                try #require(await ShellFixtures.eventually { rig.service.portals.value.count == 1 })
            }
            rig.sessionIsCurrent.value = false
            release.finish()
            await task.value
            #expect(rig.opened.value.isEmpty, "\(call)")
        }
    }

    @Test("a plan change answered after the session ended is neither shown nor kept")
    func planChangeAfterSessionEnded() async throws {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        let (gate, release) = AsyncStream<Void>.makeStream()
        rig.service.gate.value = gate
        rig.service.planChangeAnswer.value = { SubscriptionSnapshot(.active(plan: $0, renewsOn: Self.renews)) }
        rig.page.showChangePlan()
        let change = Task { await rig.page.changePlan(to: .pro) }
        try #require(await ShellFixtures.eventually { rig.service.planChanges.value == [.pro] })
        rig.sessionIsCurrent.value = false
        release.finish()
        await change.value
        #expect(rig.subscription.currentPlan == .plus)
        #expect(rig.store.saves.value.isEmpty)
    }

    @Test("an action that fails for any other reason keeps the plan and reaches nobody")
    func otherActionFailureKeepsPlan() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.service.portalAnswer.value = { _ in throw SubscriptionServiceError.unreachable }
        await rig.page.updatePaymentMethod()
        #expect(rig.page.failure == .unreachable)
        #expect(rig.subscription.currentPlan == .plus)
        #expect(rig.store.saves.value.isEmpty)
        #expect(rig.signedOut.value == 0)
    }

    @Test("Open checkout again answered already subscribed keeps the waiting sheet through the read and shows the paid plan")
    func alreadySubscribedWhileWaiting() async {
        let rig = Rig()
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        rig.service.checkoutAnswer.value = { _ in throw SubscriptionServiceError.alreadySubscribed }
        let (gate, release) = AsyncStream<Void>.makeStream()
        rig.service.readGate.value = gate
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
        let before = rig.service.reads.value
        let again = Task { await rig.page.openCheckoutAgain() }
        _ = await ShellFixtures.eventually { rig.service.reads.value > before }
        #expect(rig.page.sheet == .waiting(.plus), "kept while the subscription is read")
        release.finish()
        await again.value
        #expect(rig.page.sheet == .subscribed(.plus))
        #expect(rig.page.failure == nil)
    }

    @Test("Open checkout again answered already subscribed, with the plan not showing yet, keeps waiting with nothing said")
    func alreadySubscribedWhileWaitingNotShown() async {
        let rig = Rig()
        rig.page.choose(.plus)
        await rig.page.continueToCheckout()
        rig.service.checkoutAnswer.value = { _ in throw SubscriptionServiceError.alreadySubscribed }
        await rig.page.openCheckoutAgain()
        #expect(rig.page.sheet == .waiting(.plus))
        #expect(rig.page.failure == nil && !rig.page.canRetry)
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
        await rig.page.checkWaiting()
        #expect(rig.page.sheet == .subscribed(.plus))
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

    @Test("Update opens Stripe's page for the payment method; View receipts, the fallback, opens the portal")
    func portal() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        #expect(await rig.page.updatePaymentMethod())
        await rig.page.viewReceipts()
        #expect(rig.service.portals.value == [.paymentMethodUpdate, nil])
        #expect(rig.opened.value == [Self.portalPage, Self.portalPage])
    }

    @Test("an online ending plan shows its actual price and both actions; ended plans retain billing history")
    func onlineManagement() throws {
        func rig(_ json: String) throws -> Rig {
            Rig(stored: try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: Data(json.utf8)))
        }
        let ending = try rig(#"{"status":"cancelled","plan":"plus","ends_on":"2027-02-15T00:00:00Z","management":{"condition":"ending","date":"2027-02-15T00:00:00Z","amount_cents":1400,"currency":"usd","interval":"month","interval_count":1}}"#)
        #expect(try details(ending).canChangePlan)
        #expect(try details(ending).planLine == "Plus, $14.00 per month")
        #expect(ending.page.subscription.snapshot.management?.condition == "ending")
        let ended = try rig(#"{"status":"none","management":{"condition":"ended"}}"#)
        #expect(ended.page.receiptsKey != nil && ended.page.content == .choose)
        let paused = try rig(#"{"status":"none","management":{"condition":"paused","date":"2027-02-15T00:00:00Z"}}"#)
        #expect(paused.page.restrictedStatus?.contains("Payments paused") == true)
    }

    @Test("the current price uses Stripe's units even when the plan list uses whole shillings")
    func onlineManagementAmountUnits() throws {
        let data = Data(#"{"status":"cancelled","plan":"plus","ends_on":"2027-02-15T00:00:00Z","management":{"condition":"ending","amount_cents":500000,"currency":"ugx","interval":"month","interval_count":1}}"#.utf8)
        let state = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data)
        let plans = [SubscriptionPlanDetails(key: "plus", name: "Plus", amountCents: 6000, currency: "ugx")]
        let content = SubscriptionPageContent.make(state, plans: plans, clock: Fixture.clock)
        guard case .subscription(let details) = content else {
            Issue.record("Expected subscription details")
            return
        }
        #expect(details.planLine == "Plus, UGX\u{A0}5,000 per month")
    }

    private static func resumeReview() throws -> SubscriptionChangeReview {
        try JSONDecoder.subscription.decode(SubscriptionChangeReview.self, from: Data(
            #"{"token":"once","action":"resume","plan":"plus","amount_cents":1400,"currency":"usd","interval":"month","interval_count":1,"effective_at":"2027-01-15T00:00:00Z","period_ends_at":"2027-02-15T00:00:00Z","adjustment_cents":0,"restarts_renewal":true}"#.utf8))
    }

    private static func upgradeReview() throws -> SubscriptionChangeReview {
        try JSONDecoder.subscription.decode(SubscriptionChangeReview.self, from: Data(
            #"{"token":"once","action":"change","plan":"pro","amount_cents":10000,"currency":"usd","interval":"month","interval_count":1,"effective_at":"2027-01-25T00:00:00Z","period_ends_at":"2027-02-15T00:00:00Z","adjustment_cents":4000,"charged_now":true,"restarts_renewal":false}"#.utf8))
    }

    @Test("a management read completed after sign-out cannot open a legacy cancellation sheet")
    func staleManagementRead() async throws {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        rig.service.readGate.value = gate
        let task = Task { await rig.page.reviewCancellation() }
        try #require(await ShellFixtures.eventually { rig.service.reads.value == 1 })
        rig.sessionIsCurrent.value = false
        release.finish()
        await task.value
        #expect(rig.page.sheet == nil)
        #expect(rig.store.saves.value.isEmpty)
    }

    @Test("review terms from an ended session are neither shown nor confirmed")
    func staleReview() async throws {
        let rig = Rig()
        let terms = try Self.resumeReview()
        let current = rig.sessionIsCurrent
        rig.service.reviewAnswer.value = { _, _ in
            current.value = false
            return terms
        }
        await rig.page.review(.resume)
        #expect(rig.page.sheet == nil)
        await rig.page.confirmReview()
        #expect(rig.service.confirmations.value.isEmpty)
    }

    @Test("confirming terms after sign-out sends nothing")
    func staleConfirmation() async throws {
        let rig = Rig()
        let terms = try Self.resumeReview()
        rig.service.reviewAnswer.value = { _, _ in terms }
        await rig.page.review(.resume)
        try #require(rig.page.sheet == .review(terms))
        rig.sessionIsCurrent.value = false
        await rig.page.confirmReview()
        #expect(rig.service.confirmations.value.isEmpty)
    }

    @Test("an upgrade that was not paid closes the sheet, preserves the invoice link across payment-method updates, and clears once the plan changes")
    func upgradeNotPaid() async throws {
        let invoice = URL(string: "https://invoice.stripe.com/i/made_up_3")!
        for (needsAuthentication, copy, text) in [
            (false, SubscriptionCopy.upgradeDeclined,
             "Your payment didn't go through, so your plan hasn't changed. Update your payment method, then pay on Stripe's page."),
            (true, SubscriptionCopy.upgradeNeedsAuthentication,
             "Your bank needs you to confirm this payment. Finish it on Stripe's page, and your new plan starts once it's paid."),
        ] {
            let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
            rig.service.answer.value = .success(SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
            let terms = try Self.upgradeReview()
            rig.service.reviewAnswer.value = { _, _ in terms }
            rig.service.confirmAnswer.value = { _ in
                throw SubscriptionServiceError.upgradeNotPaid(needsAuthentication: needsAuthentication, invoice: invoice)
            }
            await rig.page.review(.change, plan: .pro)
            try #require(rig.page.sheet == .review(terms))
            await rig.page.confirmReview()
            #expect(rig.page.sheet == nil)
            #expect(rig.page.failure == copy)
            #expect(copy.text == text)
            #expect(rig.page.offersPaymentFix && rig.page.invoiceURL == invoice)
            #expect(rig.page.prefersPayInvoiceFirst == needsAuthentication)
            #expect(!rig.page.canRetry)
            #expect(rig.subscription.state == .active(plan: .plus, renewsOn: Self.renews))
            // Opening the portal to update the payment method preserves the failure and invoice link.
            #expect(await rig.page.updatePaymentMethod())
            #expect(rig.opened.value == [Self.portalPage])
            #expect(rig.page.failure == copy && rig.page.invoiceURL == invoice && rig.page.offersPaymentFix)
            // A refresh that updates only the payment method keeps the link available.
            rig.service.answer(.active(plan: .plus, renewsOn: Self.renews), paymentMethod: Self.visa)
            await rig.subscription.refresh()
            rig.page.noteSubscription()
            #expect(rig.page.failure == copy && rig.page.invoiceURL == invoice && rig.page.offersPaymentFix)
            // Paying on Stripe's page still works after updating the card.
            rig.page.payInvoice()
            #expect(rig.opened.value == [Self.portalPage, invoice])
            // Once the invoice is paid and the subscription moves to Pro, the banner clears.
            rig.service.answer(.active(plan: .pro, renewsOn: Self.renews), paymentMethod: Self.visa)
            await rig.subscription.refresh()
            rig.page.noteSubscription()
            #expect(rig.page.failure == nil && rig.page.invoiceURL == nil && !rig.page.offersPaymentFix)
        }
    }

    @Test("an unpaid upgrade with no invoice page uses fallback copy, and payInvoice checks session and browser failure")
    func upgradeNotPaidNoInvoice() async throws {
        for (needsAuthentication, expected) in [
            (false, SubscriptionCopy.upgradeDeclinedNoInvoice),
            (true, SubscriptionCopy.upgradeNeedsAuthenticationNoInvoice),
        ] {
            let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
            rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
            let terms = try Self.upgradeReview()
            rig.service.reviewAnswer.value = { _, _ in terms }
            rig.service.confirmAnswer.value = { _ in
                throw SubscriptionServiceError.upgradeNotPaid(needsAuthentication: needsAuthentication, invoice: nil)
            }
            await rig.page.review(.change, plan: .pro)
            await rig.page.confirmReview()
            #expect(rig.page.failure == expected)
            #expect(rig.page.offersPaymentFix && rig.page.invoiceURL == nil)
            #expect(!expected.text.contains("Stripe's page"))
            rig.page.payInvoice()
            #expect(rig.opened.value.isEmpty)
        }

        // payInvoice does nothing after sign-out, and clears invoiceURL if the browser fails to open.
        let invoice = URL(string: "https://invoice.stripe.com/i/made_up_4")!
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
        let terms = try Self.upgradeReview()
        rig.service.reviewAnswer.value = { _, _ in terms }
        rig.service.confirmAnswer.value = { _ in
            throw SubscriptionServiceError.upgradeNotPaid(needsAuthentication: false, invoice: invoice)
        }
        await rig.page.review(.change, plan: .pro)
        await rig.page.confirmReview()
        rig.sessionIsCurrent.value = false
        rig.page.payInvoice()
        #expect(rig.opened.value.isEmpty)

        rig.sessionIsCurrent.value = true
        rig.browserWorks.value = false
        rig.page.payInvoice()
        #expect(rig.page.failure == .browserFailed && rig.page.invoiceURL == nil && rig.page.canRetry)
        rig.browserWorks.value = true
        await rig.page.retry()
        #expect(rig.opened.value == [invoice, invoice])
        #expect(rig.page.failure == nil)
    }

    @Test("an unpaid upgrade banner clears on loadOnOpen after the subscription changes while the view is unmounted")
    func upgradeNotPaidClearsOnLoadOnOpen() async throws {
        let invoice = URL(string: "https://invoice.stripe.com/i/made_up_5")!
        let terms = try Self.upgradeReview()

        // Case 1: background refresh updated the snapshot to Pro while unmounted;
        // loadOnOpen clears the failure immediately even if its own refresh fails.
        do {
            let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
            rig.service.reviewAnswer.value = { _, _ in terms }
            rig.service.confirmAnswer.value = { _ in
                throw SubscriptionServiceError.upgradeNotPaid(needsAuthentication: false, invoice: invoice)
            }
            rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
            await rig.page.review(.change, plan: .pro)
            await rig.page.confirmReview()
            #expect(rig.page.failure == .upgradeDeclined && rig.page.invoiceURL == invoice)

            // Snapshot updates to Pro while SubscriptionView is unmounted (no onChange/noteSubscription).
            rig.service.answer(.active(plan: .pro, renewsOn: Self.renews))
            await rig.subscription.refresh()
            #expect(rig.page.failure == .upgradeDeclined && rig.page.invoiceURL == invoice)

            rig.service.answer.value = .failure(SubscriptionServiceError.unreachable)
            await rig.page.loadOnOpen()
            #expect(rig.page.failure == nil && rig.page.invoiceURL == nil && !rig.page.offersPaymentFix)
        }

        // Case 2: subscription was still Plus on mount, and loadOnOpen's refresh brings Pro.
        do {
            let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
            rig.service.reviewAnswer.value = { _, _ in terms }
            rig.service.confirmAnswer.value = { _ in
                throw SubscriptionServiceError.upgradeNotPaid(needsAuthentication: true, invoice: invoice)
            }
            rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
            await rig.page.review(.change, plan: .pro)
            await rig.page.confirmReview()
            #expect(rig.page.failure == .upgradeNeedsAuthentication && rig.page.invoiceURL == invoice)

            rig.service.answer(.active(plan: .pro, renewsOn: Self.renews))
            await rig.page.loadOnOpen()
            #expect(rig.page.failure == nil && rig.page.invoiceURL == nil && !rig.page.offersPaymentFix)
        }
    }

    @Test("an unpaid upgrade whose immediate post-402 refresh already shows the upgraded plan clears failure and invoiceURL")
    func upgradeNotPaidClearsWhenImmediateRefreshShowsNewState() async throws {
        let invoice = URL(string: "https://invoice.stripe.com/i/made_up_6")!
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        let terms = try Self.upgradeReview()
        rig.service.reviewAnswer.value = { _, _ in terms }
        rig.service.confirmAnswer.value = { _ in
            throw SubscriptionServiceError.upgradeNotPaid(needsAuthentication: false, invoice: invoice)
        }
        // The refresh immediately after 402 already returns the upgraded Pro state.
        rig.service.answer(.active(plan: .pro, renewsOn: Self.renews))

        await rig.page.review(.change, plan: .pro)
        await rig.page.confirmReview()
        #expect(rig.subscription.state == .active(plan: .pro, renewsOn: Self.renews))
        #expect(rig.page.sheet == nil)
        #expect(rig.page.failure == nil && rig.page.invoiceURL == nil && !rig.page.offersPaymentFix)
    }

    @Test("an unpaid upgrade preserves failure and invoiceURL when post-402 refresh only updates a stale renewal date")
    func upgradeNotPaidPreservesFailureAcrossStaleRenewalDateRefresh() async throws {
        let invoice = URL(string: "https://invoice.stripe.com/i/made_up_7")!
        let staleRenews = Fixture.day("2027-02-15")
        let freshRenews = Fixture.day("2027-03-15")
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: staleRenews)))
        let terms = try Self.upgradeReview()
        rig.service.reviewAnswer.value = { _, _ in terms }
        rig.service.confirmAnswer.value = { _ in
            throw SubscriptionServiceError.upgradeNotPaid(needsAuthentication: false, invoice: invoice)
        }
        // Post-402 refresh brings a newer renewal date, still on Plus.
        rig.service.answer(.active(plan: .plus, renewsOn: freshRenews))

        await rig.page.review(.change, plan: .pro)
        await rig.page.confirmReview()
        #expect(rig.subscription.state == .active(plan: .plus, renewsOn: freshRenews))
        #expect(rig.page.failure == .upgradeDeclined && rig.page.invoiceURL == invoice && rig.page.offersPaymentFix)

        // A later refresh that moves to Pro clears the banner and invoice link.
        rig.service.answer(.active(plan: .pro, renewsOn: freshRenews))
        await rig.subscription.refresh()
        rig.page.noteSubscription()
        #expect(rig.page.failure == nil && rig.page.invoiceURL == nil && !rig.page.offersPaymentFix)
    }

    @Test("an ending plan reviews the actual price and requires confirmation to restart renewal")
    func reviewResume() async throws {
        let rig = Rig(stored: SubscriptionSnapshot(.cancelled(plan: .plus, endsOn: Self.renews)))
        let review = try Self.resumeReview()
        rig.service.reviewAnswer.value = { _, _ in review }
        rig.service.confirmAnswer.value = { _ in SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)) }
        await rig.page.review(.resume)
        #expect(rig.page.sheet == .review(review))
        #expect(rig.service.confirmations.value.isEmpty)
        rig.page.dismiss()
        #expect(rig.subscription.state == .cancelled(plan: .plus, endsOn: Self.renews))
        await rig.page.review(.resume)
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        rig.service.gate.value = gate
        let confirmation = Task { await rig.page.confirmReview() }
        try #require(await ShellFixtures.eventually { rig.service.confirmations.value.count == 1 })
        rig.page.dismiss()
        #expect(rig.page.sheet == .review(review), "the reviewed terms stay visible while renewal is being confirmed")
        release.finish()
        await confirmation.value
        #expect(rig.service.confirmations.value == ["once"])
        #expect(rig.subscription.state == .active(plan: .plus, renewsOn: Self.renews))
    }

    @Test("Change plan shows the plans with this one marked; another changes the plan in the app and closes (FR-014)")
    func changePlan() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews), paymentMethod: Self.visa))
        let changed = SubscriptionSnapshot(
            .active(plan: .pro, renewsOn: Self.renews), paymentMethod: Self.visa,
            nextPayment: SubscriptionNextPayment(amountCents: 18_000, currency: "usd"))
        rig.service.planChangeAnswer.value = { _ in changed }
        rig.page.showChangePlan()
        #expect(rig.page.sheet == .changePlan)
        #expect(SubscriptionCopy.yourPlan.text == "Your plan")
        await rig.page.changePlan(to: .plus)
        #expect(rig.service.planChanges.value.isEmpty, "the plan the owner has is not a change")
        await rig.page.changePlan(to: .pro)
        #expect(rig.service.planChanges.value == [.pro])
        #expect(rig.page.sheet == nil && rig.page.failure == nil)
        #expect(rig.subscription.snapshot == changed)
        #expect(rig.store.stored.value == changed, "the answer is kept on this Mac as a read is")
        #expect(rig.service.portals.value.isEmpty && rig.opened.value.isEmpty, "no Stripe page opens")
    }

    @Test("a plan change that fails keeps the sheet with the reason, and Try again changes it")
    func changePlanFails() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.service.planChangeAnswer.value = { _ in throw SubscriptionServiceError.stripeFailed }
        rig.page.showChangePlan()
        await rig.page.changePlan(to: .starter)
        #expect(rig.page.sheet == .changePlan)
        #expect(rig.page.failure == .stripeFailed && rig.page.canRetry)
        #expect(rig.subscription.currentPlan == .plus)
        rig.service.planChangeAnswer.value = { SubscriptionSnapshot(.active(plan: $0, renewsOn: Self.renews)) }
        await rig.page.retry()
        #expect(rig.service.planChanges.value == [.starter, .starter])
        #expect(rig.page.sheet == nil && rig.page.failure == nil)
        #expect(rig.subscription.currentPlan == .starter)
    }

    @Test("pressing a plan twice changes it once")
    func changePlanTwice() async throws {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.service.planChangeAnswer.value = { SubscriptionSnapshot(.active(plan: $0, renewsOn: Self.renews)) }
        let (gate, release) = AsyncStream<Void>.makeStream()
        rig.service.gate.value = gate
        rig.page.showChangePlan()
        let first = Task { await rig.page.changePlan(to: .pro) }
        try #require(await ShellFixtures.eventually { rig.service.planChanges.value.count == 1 })
        #expect(rig.page.isWorking)
        await rig.page.changePlan(to: .starter)
        rig.page.dismiss()
        #expect(rig.page.sheet == .changePlan, "the sheet stays while the change is under way")
        release.finish()
        await first.value
        #expect(rig.service.planChanges.value == [.pro])
        #expect(rig.subscription.currentPlan == .pro)
    }

    @Test("a plan change the service refuses for want of a subscription closes the sheet and reads it again")
    func changePlanNothingToManage() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.service.planChangeAnswer.value = { _ in throw SubscriptionServiceError.nothingToManage }
        rig.service.answer(.cancelled(plan: .plus, endsOn: Self.renews))
        rig.page.showChangePlan()
        await rig.page.changePlan(to: .pro)
        #expect(rig.page.sheet == nil)
        #expect(rig.page.failure == .nothingToManage && !rig.page.canRetry)
        #expect(rig.subscription.state == .cancelled(plan: .plus, endsOn: Self.renews))
    }

    @Test("Cancel subscription asks once, with the end date, then cancels in the app and closes (FR-015)")
    func cancelSubscription() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.service.cancelSubscriptionAnswer.value = { SubscriptionSnapshot(.cancelled(plan: .plus, endsOn: Self.renews)) }
        rig.page.askToCancel()
        #expect(rig.page.sheet == .confirmCancel)
        #expect(rig.service.subscriptionCancels.value == 0)
        #expect(SubscriptionCopy.cancelBody(endsOn: Self.renews, clock: Fixture.clock)
            == "Your subscription ends on February 15, 2027. No further payment is taken. "
            + "Your tasks, rules and history stay on this Mac.")
        await rig.page.confirmCancel()
        #expect(rig.service.subscriptionCancels.value == 1)
        #expect(rig.page.sheet == nil && rig.page.failure == nil)
        #expect(rig.subscription.state == .cancelled(plan: .plus, endsOn: Self.renews))
        #expect(rig.store.stored.value.state == .cancelled(plan: .plus, endsOn: Self.renews))
        #expect(rig.service.portals.value.isEmpty && rig.opened.value.isEmpty, "no Stripe page opens")
        guard case .subscription(let details) = rig.page.content else {
            Issue.record("the page shows the plans")
            return
        }
        #expect(details.chip == .cancelledChip && !details.canCancel)
    }

    // Finding 1 of the sixth review of #301: Confirm's answer was made up
    // before a payment failed; a read showed the failure and the owner
    // saved a note; then Confirm's answer arrives.
    @Test("a cancel answered after a later read showed a failed payment replaces neither it nor the note saved on it",
          arguments: [true, false])
    func cancelAnsweredAfterADecline(rereadWorks: Bool) async throws {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.service.cancelSubscriptionAnswer.value = { SubscriptionSnapshot(.cancelled(plan: .plus, endsOn: Self.renews)) }
        let (gate, release) = AsyncStream<Void>.makeStream()
        rig.service.gate.value = gate
        rig.page.askToCancel()
        let confirm = Task { await rig.page.confirmCancel() }
        try #require(await ShellFixtures.eventually { rig.service.subscriptionCancels.value == 1 })

        let due = SubscriptionPaymentDue(plan: .plus, amountCents: 2000, declinedOn: Fixture.day("2027-01-15"), payBy: Fixture.day("2027-01-29"))
        rig.service.answer(.paymentDue(due))
        #expect(await rig.subscription.refresh())
        try rig.subscription.saveNote(for: due, previousCount: 0, text: "made-up note")
        if !rereadWorks { rig.service.answer.value = .failure(SubscriptionServiceError.unreachable) }

        release.finish()
        await confirm.value
        #expect(rig.subscription.state == .paymentDue(due))
        #expect(rig.subscription.snapshot.localNotes.map(\.text) == ["made-up note"])
        #expect(rig.store.stored.value.state == .paymentDue(due))
        #expect(rig.store.stored.value.localNotes.count == 1)
    }

    // Finding 3 of the seventh review of #301: the overlap in the other
    // direction. A read was already on its way when Confirm was sent; the
    // service handled Confirm first, then a payment failed, then the read,
    // whose answer arrives before Confirm's.
    @Test("a cancel sent while a read was unanswered does not replace the failed payment that read showed: the subscription is read again")
    func cancelSentDuringARead() async throws {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.service.cancelSubscriptionAnswer.value = { SubscriptionSnapshot(.cancelled(plan: .plus, endsOn: Self.renews)) }
        let (readGate, releaseRead) = AsyncStream<Void>.makeStream()
        rig.service.readGate.value = readGate
        let reads = rig.service.reads.value
        let read = Task { await rig.subscription.refresh() }
        try #require(await ShellFixtures.eventually { rig.service.reads.value == reads + 1 })

        let (gate, release) = AsyncStream<Void>.makeStream()
        rig.service.gate.value = gate
        rig.page.askToCancel()
        let confirm = Task { await rig.page.confirmCancel() }
        try #require(await ShellFixtures.eventually { rig.service.subscriptionCancels.value == 1 })

        let due = SubscriptionPaymentDue(plan: .plus, amountCents: 2000, declinedOn: Fixture.day("2027-01-15"), payBy: Fixture.day("2027-01-29"))
        rig.service.answer(.paymentDue(due))
        rig.service.readGate.value = nil
        releaseRead.finish()
        #expect(await read.value)
        #expect(rig.subscription.state == .paymentDue(due))

        release.finish()
        await confirm.value
        #expect(rig.service.reads.value == reads + 2, "read again after the overlap")
        #expect(rig.subscription.state == .paymentDue(due))
        #expect(rig.store.stored.value.state == .paymentDue(due))
        #expect(rig.page.sheet == nil)

        // With no overlap the answer is shown as it is, and nothing more is read.
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
        #expect(await rig.subscription.refresh())
        rig.service.gate.value = nil
        let before = rig.service.reads.value
        rig.page.askToCancel()
        await rig.page.confirmCancel()
        #expect(rig.subscription.state == .cancelled(plan: .plus, endsOn: Self.renews))
        #expect(rig.service.reads.value == before)
    }

    @Test("pressing Cancel subscription twice cancels once, and Keep subscription waits for it")
    func cancelTwice() async throws {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.service.cancelSubscriptionAnswer.value = { SubscriptionSnapshot(.cancelled(plan: .plus, endsOn: Self.renews)) }
        let (gate, release) = AsyncStream<Void>.makeStream()
        rig.service.gate.value = gate
        rig.page.askToCancel()
        let first = Task { await rig.page.confirmCancel() }
        try #require(await ShellFixtures.eventually { rig.service.subscriptionCancels.value == 1 })
        await rig.page.confirmCancel()
        rig.page.dismiss()
        #expect(rig.page.sheet == .confirmCancel)
        release.finish()
        await first.value
        #expect(rig.service.subscriptionCancels.value == 1)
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

    @Test("a cancel that fails keeps the question open with the reason, and Try again cancels")
    func cancelFailsInSheet() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.service.cancelSubscriptionAnswer.value = { throw SubscriptionServiceError.unreachable }
        rig.page.askToCancel()
        await rig.page.confirmCancel()
        #expect(rig.page.sheet == .confirmCancel)
        #expect(rig.page.failure == .unreachable && rig.page.canRetry)
        #expect(rig.subscription.state == .active(plan: .plus, renewsOn: Self.renews))
        rig.service.cancelSubscriptionAnswer.value = { SubscriptionSnapshot(.cancelled(plan: .plus, endsOn: Self.renews)) }
        await rig.page.retry()
        #expect(rig.service.subscriptionCancels.value == 2)
        #expect(rig.page.sheet == nil && rig.page.failure == nil)
        #expect(rig.subscription.state == .cancelled(plan: .plus, endsOn: Self.renews))
    }

    // MARK: receipts (FR-012, FR-013)

    @Test("the receipts are read for a subscription and listed newest first, with date, amount, plan and Paid")
    func receiptsListed() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.service.receiptsAnswer.value = .success(Self.receipts)
        #expect(rig.page.receipts == .loading)
        await rig.page.loadReceipts()
        #expect(rig.service.receiptReads.value == 1)
        #expect(rig.page.receipts == .loaded([Self.receipts[1], Self.receipts[0], Self.receipts[2]]))
        #expect(SubscriptionCopy.receiptAmount(Self.receipts[1], plans: Fixture.plans, clock: Fixture.clock) == "$21.63, Plus")
        #expect(SubscriptionCopy.receiptAmount(Self.receipts[2], plans: Fixture.plans, clock: Fixture.clock) == "$7.00")
        #expect(SubscriptionCopy.date(Self.receipts[1].paidOn, clock: Fixture.clock) == "January 15, 2027")
        #expect(SubscriptionCopy.paid.text == "Paid" && SubscriptionCopy.view.text == "View")
        #expect(rig.store.saves.value.isEmpty, "receipts are never kept on this Mac")
    }

    @Test("View opens the receipt's Stripe page in the browser, and a browser that does not open can be tried again")
    func viewReceipt() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        rig.page.viewReceipt(Self.receipts[1])
        #expect(rig.opened.value == [Self.receiptPage])
        #expect(rig.service.portals.value.isEmpty)
        rig.browserWorks.value = false
        rig.page.viewReceipt(Self.receipts[1])
        #expect(rig.page.failure == .browserFailed && rig.page.canRetry)
        rig.browserWorks.value = true
        await rig.page.retry()
        #expect(rig.opened.value == [Self.receiptPage, Self.receiptPage, Self.receiptPage])
        #expect(rig.page.failure == nil)
    }

    @Test("with no receipts the list says so; a read that fails falls back to View receipts")
    func receiptsEmptyOrFailed() async {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.renews)))
        await rig.page.loadReceipts()
        #expect(rig.page.receipts == .loaded([]))
        rig.service.receiptsAnswer.value = .failure(SubscriptionServiceError.stripeFailed)
        await rig.page.loadReceipts()
        #expect(rig.page.receipts == .failed)
        #expect(rig.page.failure == nil, "a list that cannot be read is not a failure of the owner's action")
        await rig.page.viewReceipts()
        #expect(rig.service.portals.value == [nil])
    }

    @Test("receipts are read only while the page shows a subscription, and again after each read of it")
    func receiptsKey() async {
        let rig = Rig()
        #expect(rig.page.receiptsKey == nil)
        await rig.page.loadReceipts()
        #expect(rig.service.receiptReads.value == 0)
        rig.service.answer(.active(plan: .plus, renewsOn: Self.renews))
        await rig.subscription.refresh()
        let first = rig.page.receiptsKey
        #expect(first != nil)
        await rig.subscription.refresh()
        #expect(rig.page.receiptsKey != first, "a read that answers the same still reads the receipts again")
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
        rig.runtime.fakeSubscriptionStore.stored.value = SubscriptionSnapshot(.paymentDue(Fixture.declined))
        let context = rig.context(subscriptionAccount: FakeSubscriptionStore.account)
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
