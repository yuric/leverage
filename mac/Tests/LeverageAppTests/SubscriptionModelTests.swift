import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

/// The subscription's state on this Mac (FR-023), the account row's second
/// line and the menu's plan (FR-001 to FR-003), and the Needs you item of a
/// failed payment, which the app opens from that state (FR-017 to FR-019).
@MainActor
@Suite("Subscription")
struct SubscriptionModelTests {
    nonisolated static let utc = TimeZone(identifier: "UTC")!
    nonisolated static func day(_ text: String) -> Date {
        let style = Date.ISO8601FormatStyle(timeZone: utc).year().month().day().dateSeparator(.dash)
        return try! Date(text, strategy: style)
    }

    static let clock: SubscriptionClock = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        return SubscriptionClock(
            now: { day("2027-02-01") }, calendar: calendar, locale: Locale(identifier: "en_US"))
    }()

    static let plans = FakeSubscriptionService.samplePlans

    static let declined = SubscriptionPaymentDue(
        plan: .plus, amountCents: 2000, declinedOn: day("2027-01-15"), payBy: day("2027-01-29"))

    func makeModel(
        stored: SubscriptionState = .none, service: FakeSubscriptionService = FakeSubscriptionService(),
        store: FakeSubscriptionStore? = nil, notifier: FakeNotifier = FakeNotifier(),
        onSignedOut: @escaping @MainActor () -> Void = {}
    ) -> (SubscriptionModel, FakeSubscriptionStore) {
        let store = store ?? FakeSubscriptionStore(stored: stored)
        let plansStore = FakeSubscriptionPlansStore(stored: Self.plans)
        return (
            SubscriptionModel(
                store: store, plansStore: plansStore, service: service, notifier: notifier, clock: Self.clock,
                onSignedOut: onSignedOut),
            store)
    }

    // MARK: the service refuses the session (401)

    @Test("a read the service refuses as signed out forgets the kept plan, on screen and on this Mac, and says so once")
    func signedOutReadForgetsPlan() async {
        let service = FakeSubscriptionService()
        service.answer(.active(plan: .plus, renewsOn: Self.day("2027-02-15")))
        let signedOut = Locked(0)
        let (model, store) = makeModel(service: service, onSignedOut: { signedOut.value += 1 })
        #expect(await model.refresh())
        #expect(model.currentPlan == .plus)
        service.answer.value = .failure(SubscriptionServiceError.signedOut)
        #expect(await model.refresh() == false)
        #expect(model.currentPlan == nil)
        #expect(model.state == .none)
        #expect(model.rowLine == SubscriptionLine(text: "No subscription", isProblem: false))
        #expect(model.menuLine == "No subscription")
        #expect(store.stored.value == SubscriptionSnapshot.none)
        #expect(signedOut.value == 1)
    }

    @Test("a refused read forgets a failed payment's item and its notes too")
    func signedOutReadForgetsPaymentDue() async {
        let service = FakeSubscriptionService()
        var kept = SubscriptionSnapshot(.paymentDue(Self.declined))
        kept.localNotes = [InboxNote(
            id: UUID(), inboxItemID: SubscriptionModel.itemID, text: "made-up note", createdAt: Self.day("2027-01-20"))]
        let (model, store) = makeModel(service: service, store: FakeSubscriptionStore(stored: kept))
        #expect(model.needsYouRows.count == 1)
        service.answer.value = .failure(SubscriptionServiceError.signedOut)
        await model.refresh()
        #expect(model.needsYouRows.isEmpty)
        #expect(model.paymentDue == nil)
        #expect(store.stored.value == SubscriptionSnapshot.none)
    }

    @Test("a plans read the service refuses as signed out forgets the kept plan and says so")
    func signedOutPlansRead() async {
        let service = FakeSubscriptionService()
        service.plansAnswer.value = .failure(SubscriptionServiceError.signedOut)
        let signedOut = Locked(0)
        let (model, store) = makeModel(
            stored: .active(plan: .plus, renewsOn: Self.day("2027-02-15")), service: service,
            onSignedOut: { signedOut.value += 1 })
        #expect(await model.refreshPlans() == false)
        #expect(model.currentPlan == nil)
        #expect(store.stored.value == SubscriptionSnapshot.none)
        #expect(signedOut.value == 1)
        #expect(model.plans == Self.plans, "the plan list needs no sign-in and is kept")
    }

    @Test("a network failure, an unreachable service or an answer not understood keeps the plan and signs nobody out",
          arguments: [
              URLError(.notConnectedToInternet) as any Error, SubscriptionServiceError.unreachable,
              SubscriptionServiceError.invalidResponse,
          ])
    func otherFailuresKeepPlan(error: any Error) async {
        let service = FakeSubscriptionService()
        service.answer.value = .failure(error)
        service.plansAnswer.value = .failure(error)
        let signedOut = Locked(0)
        let (model, store) = makeModel(
            stored: .active(plan: .plus, renewsOn: Self.day("2027-02-15")), service: service,
            onSignedOut: { signedOut.value += 1 })
        #expect(await model.refresh() == false)
        #expect(await model.refreshPlans() == false)
        #expect(model.currentPlan == .plus)
        #expect(store.saves.value.isEmpty)
        #expect(signedOut.value == 0)
    }

    // MARK: the state on this Mac

    @Test("the row shows the stored state before the service is read")
    func storedFirst() {
        let service = FakeSubscriptionService()
        let (model, _) = makeModel(stored: .active(plan: .plus, renewsOn: Self.day("2027-02-15")), service: service)
        #expect(model.state == .active(plan: .plus, renewsOn: Self.day("2027-02-15")))
        #expect(model.rowLine == SubscriptionLine(text: "Plus", isProblem: false))
        #expect(service.reads.value == 0)
    }

    @Test("a read keeps the service's answer on this Mac; the stand-in service reports no subscription")
    func refreshSaves() async {
        let (model, store) = makeModel(stored: .active(plan: .pro, renewsOn: Self.day("2027-02-15")))
        await model.refresh()
        #expect(model.state == .none)
        #expect(store.stored.value == SubscriptionSnapshot.none)
        #expect(model.rowLine == SubscriptionLine(text: "No subscription", isProblem: false))
    }

    @Test("a read that fails keeps the state the Mac had and saves nothing")
    func failedReadKeepsState() async {
        let service = FakeSubscriptionService()
        service.answer.value = .failure(URLError(.notConnectedToInternet))
        let kept = SubscriptionState.active(plan: .starter, renewsOn: Self.day("2027-02-15"))
        let (model, store) = makeModel(stored: kept, service: service)
        await model.refresh()
        #expect(model.state == kept)
        #expect(store.saves.value.isEmpty)
    }

    @Test("a cold launch with nothing kept shows No subscription, and a failed first read keeps that and saves nothing")
    func coldLaunch() async {
        let service = FakeSubscriptionService()
        service.answer.value = .failure(URLError(.notConnectedToInternet))
        let (model, store) = makeModel(service: service)
        #expect(model.state == .none)
        #expect(model.rowLine == SubscriptionLine(text: "No subscription", isProblem: false))
        #expect(model.needsYouRow == nil)
        #expect(await model.refresh() == false)
        #expect(model.state == .none)
        #expect(store.saves.value.isEmpty)
    }

    @Test("a warm launch shows what the last run kept, and the first read replaces it")
    func warmLaunch() async {
        let first = FakeSubscriptionService()
        first.answer(.active(plan: .plus, renewsOn: Self.day("2027-02-15")), paymentMethod: nil)
        let (before, store) = makeModel(service: first)
        await before.refresh()
        let second = FakeSubscriptionService()
        second.answer(.active(plan: .pro, renewsOn: Self.day("2027-03-15")))
        let (after, _) = makeModel(service: second, store: store)
        #expect(after.state == .active(plan: .plus, renewsOn: Self.day("2027-02-15")), "before any read")
        #expect(second.reads.value == 0)
        await after.refresh()
        #expect(after.state == .active(plan: .pro, renewsOn: Self.day("2027-03-15")))
    }

    @Test("an offline launch keeps showing the kept state, a failed payment's item included, and announces nothing")
    func offlineLaunch() async {
        let service = FakeSubscriptionService()
        service.answer.value = .failure(URLError(.notConnectedToInternet))
        let notifier = FakeNotifier()
        let (model, store) = makeModel(stored: .paymentDue(Self.declined), service: service, notifier: notifier)
        #expect(await model.refresh() == false)
        #expect(model.paymentDue == Self.declined)
        #expect(model.needsYouRows.count == 1)
        #expect(model.rowLine == SubscriptionLine(text: "Card declined", isProblem: true))
        #expect(store.saves.value.isEmpty)
        #expect(notifier.posted.value.isEmpty)
    }

    @Test("a failed read after a good one keeps the good state")
    func failedReadAfterGoodRead() async {
        let service = FakeSubscriptionService()
        service.answer(.active(plan: .plus, renewsOn: Self.day("2027-02-15")), paymentMethod: nil)
        let (model, store) = makeModel(service: service)
        await model.refresh()
        service.answer.value = .failure(SubscriptionServiceError.unreachable)
        #expect(await model.refresh() == false)
        #expect(model.state == .active(plan: .plus, renewsOn: Self.day("2027-02-15")))
        #expect(store.stored.value.state == model.state)
    }

    @Test("an answer of no subscription replaces the kept state, payment method and notes")
    func noSubscriptionAnswerReplacesAll() async {
        let card = SubscriptionPaymentMethod(kind: .card, brand: "visa", last4: "4242", expMonth: 12, expYear: 2030)
        let service = FakeSubscriptionService()
        var kept = SubscriptionSnapshot(.paymentDue(Self.declined), paymentMethod: card)
        kept.localNotes = [InboxNote(
            id: UUID(), inboxItemID: SubscriptionModel.itemID, text: "made-up note", createdAt: Self.day("2027-01-20"))]
        let store = FakeSubscriptionStore(stored: kept)
        let (model, _) = makeModel(service: service, store: store)
        #expect(model.snapshot.localNotes.count == 1, "the note is kept before the read")
        service.answer(.none)
        await model.refresh()
        #expect(model.state == .none)
        #expect(model.paymentMethod == nil)
        #expect(model.snapshot.localNotes.isEmpty)
        #expect(model.needsYouRow == nil)
        #expect(store.stored.value == SubscriptionSnapshot.none)
    }

    @Test("a state that cannot be kept still shows")
    func failedSaveStillShows() async {
        let service = FakeSubscriptionService()
        service.answer(.paymentDue(Self.declined))
        let store = FakeSubscriptionStore()
        store.failure.value = CocoaError(.fileWriteNoPermission)
        let (model, _) = makeModel(service: service, store: store)
        await model.refresh()
        #expect(model.paymentDue == Self.declined)
    }

    // MARK: the row and the menu (FR-001, FR-002)

    @Test("the second line: the plan, No subscription, or Card declined as a problem")
    func rowLine() {
        let renews = Self.day("2027-02-15")
        let lines: [(SubscriptionState, SubscriptionLine)] = [
            (.none, SubscriptionLine(text: "No subscription", isProblem: false)),
            (.active(plan: .starter, renewsOn: renews), SubscriptionLine(text: "Starter", isProblem: false)),
            (.active(plan: .pro, renewsOn: renews), SubscriptionLine(text: "Pro", isProblem: false)),
            (.paymentDue(Self.declined), SubscriptionLine(text: "Card declined", isProblem: true)),
            (.cancelled(plan: .plus, endsOn: Self.day("2027-02-15")), SubscriptionLine(text: "Plus", isProblem: false)),
            (.cancelled(plan: .plus, endsOn: Self.day("2027-01-31")), SubscriptionLine(text: "No subscription", isProblem: false)),
        ]
        for (state, line) in lines {
            #expect(SubscriptionModel.rowLine(for: state, plans: Self.plans, clock: Self.clock) == line, "\(state)")
        }
    }

    @Test("the menu's header names the plan with its price, or No subscription")
    func menuLine() {
        let renews = Self.day("2027-02-15")
        #expect(SubscriptionModel.menuLine(for: .none, plans: Self.plans, clock: Self.clock) == "No subscription")
        #expect(SubscriptionModel.menuLine(for: .active(plan: .starter, renewsOn: renews), plans: Self.plans, clock: Self.clock) == "Starter, $7 a month")
        #expect(SubscriptionModel.menuLine(for: .active(plan: .plus, renewsOn: renews), plans: Self.plans, clock: Self.clock) == "Plus, $20 a month")
        #expect(SubscriptionModel.menuLine(for: .active(plan: .pro, renewsOn: renews), plans: Self.plans, clock: Self.clock) == "Pro, $100 a month")
        #expect(SubscriptionModel.menuLine(for: .paymentDue(Self.declined), plans: Self.plans, clock: Self.clock) == "Plus, $20 a month")
        #expect(
            SubscriptionModel.menuLine(for: .cancelled(plan: .pro, endsOn: Self.day("2027-01-31")), plans: Self.plans, clock: Self.clock)
                == "No subscription")
    }

    @Test("no line of the row or the menu calls the subscription an account (FR-025)")
    func words() {
        for text in SubscriptionCopy.allTexts {
            #expect(!text.lowercased().contains("account"), "\(text)")
        }
    }

    // MARK: the Needs you item (FR-017, FR-018)

    @Test("a payment due makes one Subscription item with the amount, the plan, both dates and two buttons")
    func item() throws {
        let row = try #require(SubscriptionModel.needsYouRow(for: .paymentDue(Self.declined), plans: Self.plans, clock: Self.clock))
        #expect(row.id == SubscriptionModel.itemID)
        #expect(row.kind == .subscriptionPaymentFailed)
        #expect(row.chip == "Subscription")
        #expect(row.heading == "Your subscription payment didn't go through")
        #expect(row.body == "$20.00 for Plus was declined on January 15, 2027. Update your payment method by January 29, 2027. Until then, everything keeps working.")
        #expect(row.buttons.map(\.action) == [.updatePaymentMethod, .openSubscription])
        #expect(row.buttons.map(\.label) == ["Update payment method", "Open Subscription"])
        #expect(row.taskID == nil && row.credentialID == nil)
    }

    @Test("no other state makes an item")
    func noItem() {
        let renews = Self.day("2027-02-15")
        for state in [SubscriptionState.none, .active(plan: .plus, renewsOn: renews), .cancelled(plan: .plus, endsOn: renews)] {
            #expect(SubscriptionModel.needsYouRow(for: state, plans: Self.plans, clock: Self.clock) == nil)
        }
    }

    @Test("a new failed payment is announced once, also across launches, and a later one again (FR-018)")
    func announcesOnce() async {
        let notifier = FakeNotifier()
        let service = FakeSubscriptionService()
        service.answer(.paymentDue(Self.declined))
        let store = FakeSubscriptionStore(stored: .active(plan: .plus, renewsOn: Self.day("2027-01-15")))
        let (model, _) = makeModel(service: service, store: store, notifier: notifier)

        await model.refresh()
        await model.refresh()
        #expect(notifier.posted.value.count == 1)
        let posted = notifier.posted.value.first
        #expect(posted?.itemID == SubscriptionModel.itemID)
        #expect(posted?.title == "Your subscription payment didn't go through")
        #expect(posted?.body.hasPrefix("$20.00 for Plus was declined on January 15, 2027.") == true)

        let (relaunched, _) = makeModel(service: service, store: store, notifier: notifier)
        await relaunched.refresh()
        #expect(notifier.posted.value.count == 1)

        let next = SubscriptionPaymentDue(
            plan: .plus, amountCents: 2000, declinedOn: Self.day("2027-02-15"), payBy: Self.day("2027-03-01"))
        service.answer(.paymentDue(next))
        await relaunched.refresh()
        #expect(notifier.posted.value.count == 2)
    }

    @Test("the item clears by itself when the payment is made (FR-019)")
    func clears() async {
        let service = FakeSubscriptionService()
        let (model, _) = makeModel(stored: .paymentDue(Self.declined), service: service)
        #expect(model.needsYouRow != nil)
        service.answer(.active(plan: .plus, renewsOn: Self.day("2027-02-15")))
        await model.refresh()
        #expect(model.needsYouRow == nil)
        #expect(model.rowLine == SubscriptionLine(text: "Plus", isProblem: false))
    }

    @Test("Needs you lists the Subscription item first, counts it, and runs its buttons")
    func needsYouScreen() async throws {
        let owner = FakeOwnerAPI()
        let (subscription, _) = makeModel(stored: .paymentDue(Self.declined))
        let updates = Locked(0)
        let opens = Locked(0)
        let needs = NeedsYouModel(
            api: owner, noteRead: { _ in }, openTask: { _, _ in },
            localRows: { subscription.needsYouRows },
            openPaymentUpdate: { updates.update { $0 += 1 } }, openSubscription: { opens.update { $0 += 1 } })
        #expect(needs.rows.first?.id == SubscriptionModel.itemID)
        await needs.perform(.updatePaymentMethod, on: SubscriptionModel.itemID)
        await needs.perform(.openSubscription, on: SubscriptionModel.itemID)
        #expect(updates.value == 1 && opens.value == 1)
        #expect(needs.rows.first?.id == SubscriptionModel.itemID, "both buttons leave the item open")
    }

    @Test("the Needs you count adds the Subscription item")
    func count() async throws {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        rig.runtime.fakeSubscriptionStore.stored.value = SubscriptionSnapshot(.paymentDue(Self.declined))
        try rig.runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        let model = rig.makeModel()
        await model.launch()
        let context = try #require(model.screens)
        #expect(context.needsYouCount == context.inbox.openCount + 1)
        await context.subscription.refresh()
        #expect(context.needsYouCount == context.inbox.openCount)
    }
}
