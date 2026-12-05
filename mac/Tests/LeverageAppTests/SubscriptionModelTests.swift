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

    /// The made-up hosted account the store keeps `stored` for.
    static let owner = FakeSubscriptionStore.account
    static let otherOwner = UUID(uuidString: "0D6E2C1A-7F45-4B8E-9C21-3A5D8E0F1B72")!

    func makeModel(
        stored: SubscriptionState = .none, service: FakeSubscriptionService = FakeSubscriptionService(),
        store: FakeSubscriptionStore? = nil, notifier: FakeNotifier = FakeNotifier(), account: UUID? = owner,
        sessionIsCurrent: @escaping @MainActor () -> Bool = { true },
        onSignedOut: @escaping @MainActor () -> Void = {}
    ) -> (SubscriptionModel, FakeSubscriptionStore) {
        let store = store ?? FakeSubscriptionStore(stored: stored)
        let plansStore = FakeSubscriptionPlansStore(stored: Self.plans)
        return (
            SubscriptionModel(
                store: store, plansStore: plansStore, service: service, notifier: notifier, clock: Self.clock,
                account: account, sessionIsCurrent: sessionIsCurrent, onSignedOut: onSignedOut),
            store)
    }

    @Test("a plan list answered after its session ended is neither shown nor kept, so the newer list stays")
    func lateCatalog() async throws {
        let plansStore = FakeSubscriptionPlansStore(stored: Self.plans)
        let older = SubscriptionPlanList(plans: [FakeSubscriptionService.samplePlans[0]])
        let newer = SubscriptionPlanList(plans: Array(FakeSubscriptionService.samplePlans[1...]))
        let current = Locked(true)
        let oldService = FakeSubscriptionService()
        oldService.plansAnswer.value = .success(older)
        let (gate, release) = AsyncStream<Void>.makeStream()
        oldService.plansGate.value = gate
        let old = SubscriptionModel(
            store: FakeSubscriptionStore(), plansStore: plansStore, service: oldService, notifier: FakeNotifier(),
            clock: Self.clock, account: Self.owner, sessionIsCurrent: { current.value })
        let late = Task { await old.refreshPlans() }
        try #require(await ShellFixtures.eventually { oldService.planReads.value == 1 })
        current.value = false
        let newService = FakeSubscriptionService()
        newService.plansAnswer.value = .success(newer)
        let new = SubscriptionModel(
            store: FakeSubscriptionStore(), plansStore: plansStore, service: newService, notifier: FakeNotifier(),
            clock: Self.clock, account: Self.owner)
        #expect(await new.refreshPlans())
        #expect(plansStore.stored.value == newer)
        release.finish()
        #expect(await late.value == false)
        #expect(plansStore.stored.value == newer, "the late answer did not write over the newer list")
        #expect(plansStore.saves.value == [newer])
        #expect(old.planList != older)
    }

    @Test("notes kept on a failed payment that could not be read when the model was made come back with the service's answer")
    func notesUnreadableAtStartSurvive() async {
        let service = FakeSubscriptionService()
        service.answer(.paymentDue(Self.declined))
        let notifier = FakeNotifier()
        let store = FakeSubscriptionStore(stored: Self.noted(Self.declined))
        store.failKeptReads.value = 1
        let (model, _) = makeModel(service: service, store: store, notifier: notifier)
        #expect(model.needsYouRow == nil, "unknown until the service answers")
        #expect(await model.refresh())
        #expect(model.needsYouRow?.localNotes.map(\.text) == ["made-up note"])
        #expect(store.stored.value.localNotes.map(\.text) == ["made-up note"], "not written over")
        #expect(notifier.posted.value.isEmpty, "the payment was kept, and announced, before")
    }

    static func noted(_ due: SubscriptionPaymentDue) -> SubscriptionSnapshot {
        var kept = SubscriptionSnapshot(.paymentDue(due))
        kept.localNotes = [InboxNote(
            id: UUID(), inboxItemID: SubscriptionModel.itemID, text: "made-up note", createdAt: day("2027-01-20"))]
        return kept
    }

    // MARK: whose subscription is shown

    @Test("what is kept for one hosted account is never shown to another, nor with no account")
    func keptPerAccount() {
        let store = FakeSubscriptionStore(stored: Self.noted(Self.declined))
        let (mine, _) = makeModel(store: store)
        #expect(mine.paymentDue == Self.declined)
        #expect(mine.snapshot.localNotes.count == 1)
        for account in [Self.otherOwner, nil] {
            let (theirs, _) = makeModel(store: store, account: account)
            #expect(theirs.state == .none)
            #expect(theirs.needsYouRows.isEmpty)
            #expect(theirs.snapshot.localNotes.isEmpty)
            #expect(theirs.rowLine == SubscriptionLine(text: "No subscription", isProblem: false))
        }
    }

    @Test("one account's plan, card summary and notes are never shown to another account on the same Mac")
    func planCardAndNotesStayWithTheirAccount() {
        var kept = SubscriptionSnapshot(
            .active(plan: .pro, renewsOn: Self.day("2027-02-15")),
            paymentMethod: SubscriptionPaymentMethod(kind: .card, brand: "visa", last4: "4242", expMonth: 12, expYear: 2030))
        kept.localNotes = Self.noted(Self.declined).localNotes
        let store = FakeSubscriptionStore(stored: kept)
        let (mine, _) = makeModel(store: store)
        #expect(mine.currentPlan == .pro)
        #expect(mine.paymentMethod?.last4 == "4242")
        #expect(mine.snapshot.localNotes.count == 1)
        let (theirs, _) = makeModel(store: store, account: Self.otherOwner)
        #expect(theirs.currentPlan == nil)
        #expect(theirs.paymentMethod == nil)
        #expect(theirs.snapshot.localNotes.isEmpty)
    }

    @Test("another account's answer is kept for it alone and leaves the first account's notes")
    func otherAccountWrites() async {
        let store = FakeSubscriptionStore(stored: Self.noted(Self.declined))
        let service = FakeSubscriptionService()
        service.answer(.active(plan: .pro, renewsOn: Self.day("2027-02-15")))
        let (theirs, _) = makeModel(service: service, store: store, account: Self.otherOwner)
        await theirs.refresh()
        #expect(store.stored.value.state == .paymentDue(Self.declined))
        #expect(store.stored.value.localNotes.map(\.text) == ["made-up note"])
        #expect(store.others.value[Self.otherOwner]?.state.plan == .pro)
        #expect(store.savedAccounts.value == [Self.otherOwner])
    }

    @Test("a refusal writes nothing, so a store that cannot be written never shows one account's plan to another")
    func refusalWithUnwritableStore() async {
        let store = FakeSubscriptionStore(stored: .active(plan: .plus, renewsOn: Self.day("2027-02-15")))
        store.failure.value = CocoaError(.fileWriteOutOfSpace)
        let service = FakeSubscriptionService()
        service.answer.value = .failure(SubscriptionServiceError.signedOut)
        let (model, _) = makeModel(service: service, store: store)
        await model.refresh()
        #expect(model.currentPlan == nil)
        #expect(store.saves.value.isEmpty)
        let (next, _) = makeModel(store: store, account: Self.otherOwner)
        #expect(next.currentPlan == nil)
    }

    // MARK: the service refuses the session (401)

    @Test("a read the service refuses as signed out hides the kept plan, keeps it on this Mac, and says so once")
    func signedOutReadHidesPlan() async {
        let service = FakeSubscriptionService()
        service.answer(.active(plan: .plus, renewsOn: Self.day("2027-02-15")))
        let signedOut = Locked(0)
        let (model, store) = makeModel(service: service, onSignedOut: { signedOut.value += 1 })
        #expect(await model.refresh())
        #expect(model.currentPlan == .plus)
        let saves = store.saves.value.count
        service.answer.value = .failure(SubscriptionServiceError.signedOut)
        #expect(await model.refresh() == false)
        #expect(model.currentPlan == nil)
        #expect(model.state == .none)
        #expect(model.rowLine == SubscriptionLine(text: "No subscription", isProblem: false))
        #expect(model.menuLine == "No subscription")
        #expect(store.saves.value.count == saves, "nothing is deleted")
        #expect(store.stored.value.state.plan == .plus)
        #expect(signedOut.value == 1)
        #expect(await model.refresh() == false)
        #expect(signedOut.value == 1, "said once")
    }

    @Test("a refused read hides a failed payment's item; its notes stay on this Mac for the same owner")
    func signedOutReadKeepsNotes() async {
        let service = FakeSubscriptionService()
        let store = FakeSubscriptionStore(stored: Self.noted(Self.declined))
        let (model, _) = makeModel(service: service, store: store)
        #expect(model.needsYouRows.count == 1)
        service.answer.value = .failure(SubscriptionServiceError.signedOut)
        await model.refresh()
        #expect(model.needsYouRows.isEmpty)
        #expect(model.paymentDue == nil)
        #expect(store.saves.value.isEmpty)
        #expect(store.stored.value.localNotes.map(\.text) == ["made-up note"])

        // The same owner signs in again with that payment still due: the notes come back.
        service.answer(.paymentDue(Self.declined))
        let (again, _) = makeModel(service: service, store: store)
        #expect(again.snapshot.localNotes.map(\.text) == ["made-up note"])
        await again.refresh()
        #expect(again.snapshot.localNotes.map(\.text) == ["made-up note"])
        #expect(again.needsYouRows.count == 1)
    }

    @Test("a plans read the service refuses as signed out hides the kept plan and says so")
    func signedOutPlansRead() async {
        let service = FakeSubscriptionService()
        service.plansAnswer.value = .failure(SubscriptionServiceError.signedOut)
        let signedOut = Locked(0)
        let (model, store) = makeModel(
            stored: .active(plan: .plus, renewsOn: Self.day("2027-02-15")), service: service,
            onSignedOut: { signedOut.value += 1 })
        #expect(await model.refreshPlans() == false)
        #expect(model.currentPlan == nil)
        #expect(store.saves.value.isEmpty)
        #expect(signedOut.value == 1)
        #expect(model.plans == Self.plans, "the plan list needs no sign-in and is kept")
    }

    @Test("a network failure, an unreachable service, an answer not understood or an unreadable Keychain keeps the plan and signs nobody out",
          arguments: [
              URLError(.notConnectedToInternet) as any Error, SubscriptionServiceError.unreachable,
              SubscriptionServiceError.invalidResponse, SubscriptionServiceError.sessionUnreadable,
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
        #expect(await model.entitlementsForCount() == .unlimited)
    }

    // MARK: answers from an earlier session

    @Test("an answer that arrives after the session ended is not shown or kept")
    func answerAfterSessionEnded() async {
        let service = FakeSubscriptionService()
        let (gate, release) = AsyncStream<Void>.makeStream()
        service.readGate.value = gate
        service.answer(.active(plan: .pro, renewsOn: Self.day("2027-02-15")))
        let current = Locked(true)
        let (model, store) = makeModel(
            stored: .active(plan: .plus, renewsOn: Self.day("2027-02-15")), service: service,
            sessionIsCurrent: { current.value })
        let read = Task { await model.refresh() }
        _ = await ShellFixtures.eventually { service.reads.value == 1 }
        current.value = false
        release.finish()
        #expect(await read.value == false)
        #expect(model.currentPlan == .plus)
        #expect(store.saves.value.isEmpty)
        await model.adopt(SubscriptionSnapshot(.active(plan: .starter, renewsOn: Self.day("2027-02-15"))))
        #expect(store.saves.value.isEmpty)
    }

    @Test("a refusal that arrives after the session ended neither hides nor says anything")
    func refusalAfterSessionEnded() async {
        let service = FakeSubscriptionService()
        service.answer.value = .failure(SubscriptionServiceError.signedOut)
        let signedOut = Locked(0)
        let (model, store) = makeModel(
            stored: .active(plan: .plus, renewsOn: Self.day("2027-02-15")), service: service,
            sessionIsCurrent: { false }, onSignedOut: { signedOut.value += 1 })
        await model.refresh()
        #expect(signedOut.value == 0)
        #expect(store.saves.value.isEmpty)
    }

    // MARK: the plan check before a count (FR-193)

    @Test("a plan check the service refuses as signed out ends the action, also before the app has signed out")
    func planCheckSignedOut() async {
        for refused in ["subscription", "plans"] {
            let service = FakeSubscriptionService()
            if refused == "subscription" {
                service.answer.value = .failure(SubscriptionServiceError.signedOut)
            } else {
                service.plansAnswer.value = .failure(SubscriptionServiceError.signedOut)
            }
            // onSignedOut does nothing: the app's revocation has not happened yet.
            let (model, _) = makeModel(service: service)
            #expect(await model.entitlementsForCount() == nil)
        }
        let current = Locked(true)
        let service = FakeSubscriptionService()
        let (model, _) = makeModel(service: service, sessionIsCurrent: { current.value })
        current.value = false
        #expect(await model.entitlementsForCount() == nil, "a session that ended during the check ends the action")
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

    @Test("an answer that could not be kept is kept on the next read that answers the same, so the next launch knows it")
    func failedSaveRetriedOnSameAnswer() async {
        let service = FakeSubscriptionService()
        service.answer(.none)
        let store = FakeSubscriptionStore()
        store.heard.value = false
        store.failure.value = CocoaError(.fileWriteNoPermission)
        let (model, _) = makeModel(service: service, store: store)
        #expect(!model.known)
        #expect(await model.refresh())
        #expect(model.known, "known in this run")
        #expect(!store.heard.value, "but not kept")
        // The storage recovers; the service answers the very same.
        store.failure.value = nil
        #expect(await model.refresh())
        #expect(store.saves.value.count == 2, "the unchanged answer is kept this time")
        let (relaunched, _) = makeModel(service: service, store: store)
        #expect(relaunched.known, "the next launch knows No subscription without the service")
    }

    @Test("a failed payment already kept with no notes is not announced again when the startup read failed (FR-018)")
    func keptPaymentWithoutNotesNotAnnouncedAgain() async {
        let service = FakeSubscriptionService()
        service.answer(.paymentDue(Self.declined))
        let notifier = FakeNotifier()
        let store = FakeSubscriptionStore(stored: .paymentDue(Self.declined))
        store.failKeptReads.value = 1
        let (model, _) = makeModel(service: service, store: store, notifier: notifier)
        #expect(!model.known)
        #expect(await model.refresh())
        #expect(model.paymentDue == Self.declined)
        #expect(notifier.posted.value.isEmpty, "the store already held this payment: it was announced before")
    }

    // Finding 10 on #301: the startup read and the save both fail for a
    // payment the store already held, and was announced for, before.
    @Test("a failed payment whose save fails is not announced until the store can say whether it is new (FR-018)")
    func unsavedPaymentNotAnnounced() async {
        let service = FakeSubscriptionService()
        service.answer(.paymentDue(Self.declined))
        let notifier = FakeNotifier()
        let store = FakeSubscriptionStore(stored: .paymentDue(Self.declined))
        store.failKeptReads.value = 1
        store.failure.value = CocoaError(.fileWriteNoPermission)
        let (model, _) = makeModel(service: service, store: store, notifier: notifier)
        #expect(await model.refresh())
        #expect(model.paymentDue == Self.declined, "shown")
        #expect(notifier.posted.value.isEmpty, "whether it is new is unknown: not announced")
        // The store recovers: it already held the payment, so it is never announced.
        store.failure.value = nil
        #expect(await model.refresh())
        #expect(notifier.posted.value.isEmpty)
    }

    @Test("a new failed payment whose save failed is announced once, when the store keeps it and did not hold it (FR-018)")
    func newPaymentAnnouncedWhenKept() async {
        let service = FakeSubscriptionService()
        service.answer(.paymentDue(Self.declined))
        let notifier = FakeNotifier()
        let store = FakeSubscriptionStore()
        store.failure.value = CocoaError(.fileWriteNoPermission)
        let (model, _) = makeModel(service: service, store: store, notifier: notifier)
        #expect(await model.refresh())
        #expect(notifier.posted.value.isEmpty)
        store.failure.value = nil
        #expect(await model.refresh())
        #expect(notifier.posted.value.count == 1, "the store kept it and did not hold it: new")
        #expect(await model.refresh())
        #expect(notifier.posted.value.count == 1, "announced once")
    }

    // Finding 8 of the second review of #301: the save of a new failed
    // payment fails, then the owner's note on it is saved. That save is the
    // first to establish the payment's history, and its answer is not lost:
    // the next read, which changes nothing and saves nothing, announces it.
    @Test("a new failed payment whose save failed is decided by the note saved on it, and announced by that save, once (FR-018)")
    func noteSaveDecidesTheAnnouncement() async throws {
        let service = FakeSubscriptionService()
        service.answer(.paymentDue(Self.declined))
        let notifier = FakeNotifier()
        let store = FakeSubscriptionStore()
        store.failure.value = CocoaError(.fileWriteNoPermission)
        let (model, _) = makeModel(service: service, store: store, notifier: notifier)
        #expect(await model.refresh())
        #expect(notifier.posted.value.isEmpty)
        store.failure.value = nil
        try model.saveNote(for: Self.declined, previousCount: 0, text: "made-up note")
        // Finding 6 of the third review of #301: with no read after it, so
        // that a quit before the next read loses nothing.
        await model.announcement?.value
        #expect(notifier.posted.value.count == 1, "the note's save said it was new, and announced it")
        #expect(await model.refresh())
        #expect(await model.refresh())
        #expect(notifier.posted.value.count == 1, "announced once")
        #expect(model.snapshot.localNotes.count == 1)

        // A new model over the same store, as after a restart: known.
        let (again, _) = makeModel(service: service, store: store, notifier: notifier)
        #expect(await again.refresh())
        #expect(notifier.posted.value.count == 1)
    }

    // Finding 4 of the fifth review of #301: two reads overlap, as the
    // sidebar's and the page's do. The later one says the payment failed,
    // the owner saves a note on it, and the earlier one's answer, from
    // before the failure, arrives last.
    @Test("a read answered after a later read was shown changes nothing: the failed payment and the note saved on it stay, and it is not announced again")
    func earlierReadAnsweredLast() async throws {
        let service = FakeSubscriptionService()
        let notifier = FakeNotifier()
        let store = FakeSubscriptionStore()
        let (model, _) = makeModel(service: service, store: store, notifier: notifier)
        let (waiting, release) = AsyncStream<Void>.makeStream()
        service.readGate.value = waiting
        let earlier = Task { await model.refresh() }
        while service.reads.value < 1 { try await Task.sleep(for: .milliseconds(5)) }

        service.readGate.value = nil
        service.answer(.paymentDue(Self.declined))
        #expect(await model.refresh())
        try model.saveNote(for: Self.declined, previousCount: 0, text: "made-up note")
        #expect(notifier.posted.value.count == 1)

        // What the earlier read was answered: the state before the failure.
        service.answer(.active(plan: .plus, renewsOn: Self.day("2027-02-15")))
        release.finish()
        #expect(await earlier.value == false, "its answer was dropped")
        #expect(model.state == .paymentDue(Self.declined))
        #expect(model.snapshot.localNotes.map(\.text) == ["made-up note"])
        #expect(store.stored.value.state == .paymentDue(Self.declined))
        #expect(store.stored.value.localNotes.count == 1)

        service.answer(.paymentDue(Self.declined))
        #expect(await model.refresh())
        #expect(notifier.posted.value.count == 1, "announced once")
        #expect(model.snapshot.localNotes.count == 1)
    }

    // The sixth review of #301: the store drops no note, whatever is
    // kept over it, so an answer of before the failure costs none.
    @Test("an answer of before the failure, kept over the failed payment and its note, loses neither: both are back with the next read, unannounced")
    func olderStateKeptOverANote() async throws {
        let service = FakeSubscriptionService()
        service.answer(.paymentDue(Self.declined))
        let notifier = FakeNotifier()
        let store = FakeSubscriptionStore()
        let (model, _) = makeModel(service: service, store: store, notifier: notifier)
        #expect(await model.refresh())
        try model.saveNote(for: Self.declined, previousCount: 0, text: "made-up note")
        #expect(await model.adopt(SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.day("2027-02-15")))))
        #expect(model.snapshot.localNotes.isEmpty)
        #expect(await model.refresh())
        #expect(model.state == .paymentDue(Self.declined))
        #expect(model.snapshot.localNotes.map(\.text) == ["made-up note"])
        #expect(notifier.posted.value.count == 1, "announced once")
    }

    // Finding 4 of the sixth review of #301: the count check's read is
    // answered after a later read's answer was shown.
    @Test("a count check whose read is answered after a later one was shown uses that later answer, and limits as the plan does (FR-193)")
    func countCheckThatLosesTheRace() async throws {
        let service = FakeSubscriptionService()
        service.plansAnswer.value = .success(PlanFeaturesAppTests.list())
        let model = PlanFeaturesAppTests.subscription(service: service)
        #expect(await model.refreshPlans())
        let (waiting, release) = AsyncStream<Void>.makeStream()
        service.readGate.value = waiting
        let check = Task { await model.entitlementsForCount() }
        while service.reads.value < 1 { try await Task.sleep(for: .milliseconds(5)) }
        service.readGate.value = nil
        #expect(await model.refresh())
        let allowed = model.entitlements
        try #require(allowed != .unlimited)
        release.finish()
        #expect(await check.value == allowed)
    }

    // The answer of a plan change or a cancel is the service's state after
    // it: a read sent before it arrived, and answered after, is older.
    @Test("a read sent before a cancel was answered, and answered after it, does not undo what the cancel answered")
    func readAnsweredAfterAMutation() async throws {
        let service = FakeSubscriptionService()
        let (model, _) = makeModel(service: service)
        let (waiting, release) = AsyncStream<Void>.makeStream()
        service.readGate.value = waiting
        service.answer(.active(plan: .plus, renewsOn: Self.day("2027-02-15")))
        let earlier = Task { await model.refresh() }
        while service.reads.value < 1 { try await Task.sleep(for: .milliseconds(5)) }
        let cancelled = SubscriptionSnapshot(.cancelled(plan: .plus, endsOn: Self.day("2027-02-15")))
        #expect(await model.adopt(cancelled))
        release.finish()
        #expect(await earlier.value == false)
        #expect(model.snapshot == cancelled)
    }

    @Test("a failed payment the store already held is not announced after a failed save and a note saved on it (FR-018)")
    func noteSaveOnAHeldPaymentAnnouncesNothing() async throws {
        let service = FakeSubscriptionService()
        service.answer(.paymentDue(Self.declined))
        let notifier = FakeNotifier()
        let store = FakeSubscriptionStore(stored: .paymentDue(Self.declined))
        store.failKeptReads.value = 1
        store.failure.value = CocoaError(.fileWriteNoPermission)
        let (model, _) = makeModel(service: service, store: store, notifier: notifier)
        #expect(await model.refresh())
        store.failure.value = nil
        try model.saveNote(for: Self.declined, previousCount: 0, text: "made-up note")
        #expect(await model.refresh())
        #expect(notifier.posted.value.isEmpty)
    }

    // The store kept the payment but could not read the account's history
    // (an earlier build's file): neither known nor new, also after a
    // restart, until a save can read it.
    @Test("a failed payment whose history cannot be read is not announced, across launches, until a save can read it; then once, or never if it was held (FR-018)",
          arguments: [false, true])
    func unreadableHistoryIsDecidedLater(heldBefore: Bool) async throws {
        let service = FakeSubscriptionService()
        service.answer(.paymentDue(Self.declined))
        let notifier = FakeNotifier()
        let store = FakeSubscriptionStore()
        store.historyUnreadable.value = true
        store.historyHoldsIt.value = heldBefore
        let (model, _) = makeModel(service: service, store: store, notifier: notifier)
        #expect(await model.refresh())
        #expect(await model.refresh())
        #expect(notifier.posted.value.isEmpty, "unknown: not announced")
        #expect(store.undecided.value == Self.declined)

        // The next launch shows the kept payment, and still asks.
        let (relaunched, _) = makeModel(service: service, store: store, notifier: notifier)
        #expect(relaunched.paymentDue == Self.declined)
        #expect(await relaunched.refresh())
        #expect(notifier.posted.value.isEmpty)
        store.historyUnreadable.value = false
        #expect(await relaunched.refresh())
        #expect(notifier.posted.value.count == (heldBefore ? 0 : 1))
        #expect(store.undecided.value == nil)
        let saves = store.saves.value.count
        #expect(await relaunched.refresh())
        #expect(notifier.posted.value.count == (heldBefore ? 0 : 1), "decided once")
        #expect(store.saves.value.count == saves, "and the store is no longer asked")
        let (third, _) = makeModel(service: service, store: store, notifier: notifier)
        #expect(await third.refresh())
        #expect(notifier.posted.value.count == (heldBefore ? 0 : 1))
    }

    @Test("an undecided failed payment that is paid, or replaced by another, is no longer waited for")
    func undecidedPaymentThatEnds() async {
        let service = FakeSubscriptionService()
        service.answer(.paymentDue(Self.declined))
        let notifier = FakeNotifier()
        let store = FakeSubscriptionStore()
        store.historyUnreadable.value = true
        let (model, _) = makeModel(service: service, store: store, notifier: notifier)
        #expect(await model.refresh())
        service.answer(.active(plan: .plus, renewsOn: Self.day("2027-02-15")))
        #expect(await model.refresh())
        store.historyUnreadable.value = false
        #expect(await model.refresh())
        #expect(notifier.posted.value.isEmpty && store.undecided.value == nil)
    }

    // Finding 6 of the second review of #301.
    @Test("another failed payment declined at the same moment is another payment: announced, and without the first one's notes")
    func sameMomentAnotherPayment() async throws {
        let service = FakeSubscriptionService()
        service.answer(.paymentDue(Self.declined))
        let notifier = FakeNotifier()
        let (model, _) = makeModel(service: service, notifier: notifier)
        #expect(await model.refresh())
        try model.saveNote(for: Self.declined, previousCount: 0, text: "made-up note")
        let another = SubscriptionPaymentDue(
            plan: .pro, amountCents: 10_000, declinedOn: Self.declined.declinedOn, payBy: Self.declined.payBy)
        service.answer(.paymentDue(another))
        #expect(await model.refresh())
        #expect(model.paymentDue == another && model.snapshot.localNotes.isEmpty)
        #expect(notifier.posted.value.count == 2)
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
        rig.runtime.fakeSubscriptionStore.stored.value = SubscriptionSnapshot(.paymentDue(Self.declined))
        let context = rig.context(subscriptionAccount: FakeSubscriptionStore.account)
        #expect(context.needsYouCount == context.inbox.openCount + 1)
        await context.subscription.refresh()
        #expect(context.needsYouCount == context.inbox.openCount)
    }
}
