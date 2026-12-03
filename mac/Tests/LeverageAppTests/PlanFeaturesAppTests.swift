import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// How the app applies the plan features (FR-192 to FR-197,
/// docs/subscription/plan-features.md): the entitlements the subscription
/// model gives, the counts Connect and Add token check, "Over your plan's N",
/// and the locked panel.
@MainActor
@Suite("Plan features in the app")
struct PlanFeaturesAppTests {
    static let clock = SubscriptionModelTests.clock
    static let later = SubscriptionModelTests.day("2027-03-01")

    /// No subscription: 3 agents, 1 API token, no chat or analytics. Plus: 8
    /// agents, 5 API tokens, everything on.
    static func list(chat: Bool = false) -> SubscriptionPlanList {
        SubscriptionPlanList(
            plans: [
                SubscriptionPlanDetails(
                    key: "plus", name: "Plus", amountCents: 2000, includes: ["Everything in Leverage"],
                    features: PlanFeatureSettings([
                        .agents: PlanFeatureSetting(enabled: true, limit: 8),
                        .apiTokens: PlanFeatureSetting(enabled: true, limit: 5),
                        .chat: PlanFeatureSetting(enabled: true),
                    ]),
                    featureLines: ["Up to 8 agents", "Up to 5 API tokens", "Chat and delegation"]),
            ],
            features: [PlanFeatureInfo(key: "chat", name: "Chat and delegation", counted: false)],
            noSubscription: NoSubscriptionFeatures(
                features: PlanFeatureSettings([
                    .agents: PlanFeatureSetting(enabled: true, limit: 3),
                    .apiTokens: PlanFeatureSetting(enabled: true, limit: 1),
                    .hostedApps: PlanFeatureSetting(enabled: true, limit: 1),
                    .chat: PlanFeatureSetting(enabled: chat),
                    .analytics: PlanFeatureSetting(enabled: false),
                    .imaginarium: PlanFeatureSetting(enabled: true),
                ]),
                featureLines: ["Up to 3 agents", "1 API token", "1 hosted app", "Imaginarium"]))
    }

    static func subscription(
        stored: SubscriptionState = .none, list: SubscriptionPlanList? = list(),
        service: FakeSubscriptionService = FakeSubscriptionService()
    ) -> SubscriptionModel {
        SubscriptionModel(
            store: FakeSubscriptionStore(stored: stored), plansStore: FakeSubscriptionPlansStore(list: list),
            service: service, notifier: FakeNotifier(), clock: clock)
    }

    static let noSubscription = PlanEntitlements.resolve(
        state: .none, now: Date(), plans: list(), serviceAvailable: true)

    // MARK: the subscription model

    @Test("the model gives the stored plan's features before any read, and No subscription's without one")
    func storedEntitlements() {
        let none = Self.subscription()
        #expect(none.entitlements.source == .noSubscription)
        #expect(none.entitlements.limit(.agents) == 3)
        #expect(!none.entitlements.isEnabled(.chat))
        let plus = Self.subscription(stored: .active(plan: .plus, renewsOn: Self.later))
        #expect(plus.entitlements.source == .plan(.plus))
        #expect(plus.entitlements.limit(.agents) == 8)
        #expect(plus.entitlements.isEnabled(.chat))
        #expect(plus.featureName(.chat) == "Chat and delegation")
        #expect(plus.featureName(.analytics) == "Analytics")
    }

    @Test("a list never read, or a build with no subscription service, limits nothing")
    func failsOpen() {
        #expect(Self.subscription(list: nil).entitlements == .unlimited)
        let service = FakeSubscriptionService()
        service.available.value = false
        #expect(Self.subscription(service: service).entitlements == .unlimited)
        let model = SubscriptionModel(
            store: FakeSubscriptionStore(), plansStore: FakeSubscriptionPlansStore(list: Self.list()),
            service: NoSubscriptionService(), notifier: FakeNotifier(), clock: Self.clock)
        #expect(model.entitlements == .unlimited)
    }

    @Test("a read that turns a feature on unlocks it at once, and one that turns it off locks it (FR-197)")
    func readsChangeEntitlements() async {
        let service = FakeSubscriptionService()
        service.plansAnswer.value = .success(Self.list(chat: true))
        let model = Self.subscription(service: service)
        #expect(!model.entitlements.isEnabled(.chat))
        await model.refreshPlans()
        #expect(model.entitlements.isEnabled(.chat))
        service.plansAnswer.value = .success(Self.list(chat: false))
        await model.refreshPlans()
        #expect(!model.entitlements.isEnabled(.chat))
        // Subscribing changes the plan whose features apply.
        service.answer(.active(plan: .plus, renewsOn: Self.later))
        await model.refresh()
        #expect(model.entitlements.isEnabled(.chat))
        #expect(model.entitlements.limit(.agents) == 8)
    }

    @Test("before a count is checked the subscription and the plans are read again (FR-193)")
    func readsBeforeCount() async {
        let service = FakeSubscriptionService()
        service.plansAnswer.value = .success(Self.list())
        service.answer(.active(plan: .plus, renewsOn: Self.later))
        let model = Self.subscription(service: service)
        let resolved = await model.entitlementsForCount()
        #expect(service.reads.value == 1)
        #expect(service.planReads.value == 1)
        #expect(resolved.limit(.agents) == 8)
    }

    @Test("a count check whose subscription or plans read fails limits nothing")
    func countReadFailsOpen() async {
        let service = FakeSubscriptionService()
        service.plansAnswer.value = .success(Self.list())
        service.answer.value = .failure(URLError(.timedOut))
        let model = Self.subscription(service: service)
        #expect(await model.entitlementsForCount() == .unlimited, "a subscriber never read is not held to No subscription")
        service.answer(.none)
        service.plansAnswer.value = .failure(URLError(.timedOut))
        #expect(await model.entitlementsForCount() == .unlimited)
        service.plansAnswer.value = .success(Self.list())
        #expect(await model.entitlementsForCount().limit(.agents) == 3)
    }

    @Test("while the app runs the subscription and the plans are read again on a timer, every five minutes (FR-197)")
    func readsOnATimer() async {
        #expect(SubscriptionModel.readInterval == .seconds(300))
        let service = FakeSubscriptionService()
        let model = Self.subscription(service: service)
        let watching = Task { await model.watch(activationCenter: NotificationCenter(), every: .milliseconds(20)) }
        #expect(await ShellFixtures.eventually { service.planReads.value >= 3 && service.reads.value >= 3 })
        watching.cancel()
        await watching.value
    }

    @Test("opening the Subscription page reads the subscription and the plans (FR-197)")
    func pageOpenReads() async {
        let rig = SubscriptionPageModelTests.Rig()
        await rig.page.loadOnOpen()
        #expect(rig.service.reads.value == 1)
        #expect(rig.service.planReads.value == 1)
    }

    // MARK: Connect

    /// Three agents not removed, and one removed that does not count.
    static func seats(count: Int = 3, credential: UUID? = Fixtures.loginID) -> SeatsList {
        var seats = (0..<count).map { Fixtures.seat(UUID(), name: "Agent \($0)", credential: credential, run: .running) }
        seats.append(Fixtures.seat(UUID(), name: "Gone", removed: Date(timeIntervalSince1970: 1_780_000_000)))
        return SeatsList(seats: seats, asOfSeq: 9)
    }

    private func connectOwner(seats: SeatsList) -> FakeOwnerAPI {
        let owner = Fixtures.owner(seats: seats)
        owner.script {
            $0.connectSeat = { _, key in .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat) }
        }
        return owner
    }

    @Test("Connect refuses a new agent at the plan's count, naming it, and sends nothing (FR-193)")
    func connectRefused() async {
        let owner = connectOwner(seats: Self.seats(count: 3))
        let checks = Locked(0)
        let model = ConnectAgentModel(
            api: owner, copy: { _ in }, onConnected: {},
            planCheck: {
                checks.update { $0 += 1 }
                return Self.noSubscription
            })
        await model.load()
        model.name = "Fourth"
        await model.connect()
        #expect(checks.value == 1)
        #expect(Fixtures.calls(owner, .connectSeat).isEmpty)
        #expect(model.phase == .editing)
        #expect(model.planRefusal ==
            "Without a subscription, Leverage includes up to 3 agents. Remove one to add another, or see the plans.")
    }

    @Test("Connect sends a new agent below the count, and with no count at all")
    func connectAllowed() async {
        let owner = connectOwner(seats: Self.seats(count: 2))
        let model = ConnectAgentModel(api: owner, copy: { _ in }, onConnected: {}, planCheck: { Self.noSubscription })
        await model.load()
        model.name = "Third"
        await model.connect()
        #expect(model.planRefusal == nil)
        #expect(Fixtures.calls(owner, .connectSeat).count == 1)

        let unlimited = connectOwner(seats: Self.seats(count: 40))
        let open = ConnectAgentModel(api: unlimited, copy: { _ in }, onConnected: {}, planCheck: { .unlimited })
        await open.load()
        open.name = "Forty-first"
        await open.connect()
        #expect(Fixtures.calls(unlimited, .connectSeat).count == 1)
        #expect(Fixtures.calls(unlimited, .listSeats).isEmpty, "no count, so the roster is not read for it")
    }

    @Test("a plan's count names the plan, and one API token reads in the singular")
    func refusalWords() {
        #expect(SubscriptionCopy.countRefusal(.agents, limit: 8, planName: "Plus")
            == "Your plan, Plus, includes up to 8 agents. Remove one to add another, or see the plans.")
        #expect(SubscriptionCopy.countRefusal(.apiTokens, limit: 1, planName: nil)
            == "Without a subscription, Leverage includes 1 API token. Remove one to add another, or see the plans.")
        #expect(SubscriptionCopy.countRefusal(.agents, limit: 0, planName: "Plus")
            == "Your plan, Plus, doesn't include agents. See the plans to add one.")
        #expect(SubscriptionCopy.over(3) == "Over your plan's 3")
        #expect(SubscriptionCopy.locked("Analytics") == "Your plan doesn't include Analytics.")
        #expect(SubscriptionCopy.seePlans.text == "See plans")
        for text in [SubscriptionCopy.countRefusal(.agents, limit: 3, planName: nil), SubscriptionCopy.over(3)] {
            #expect(!text.lowercased().contains("account"), "FR-025")
            #expect(BannedTerms.found(in: text).isEmpty)
        }
    }

    // MARK: Add token

    private static let token = "made-up-token-for-plan-tests"
    private let credentialID = UUID(uuidString: "12121212-1212-4212-8212-121212121212")!

    private func tokenCredential(_ id: UUID, provider: Provider = .openrouter) -> CredentialWithReading {
        CredentialWithReading(
            credential: Credential(id: id, kind: .apiToken, provider: provider, name: "Token", position: 3),
            reading: nil)
    }

    @Test("Add token refuses a new API token at the plan's count, counting every provider's (FR-193)")
    func tokenRefused() async {
        let owner = Fixtures.owner(credentials: CredentialsList(
            credentials: Fixtures.credentials().credentials + [tokenCredential(UUID(), provider: .claudeApi)],
            asOfSeq: 4))
        let runtime = FakeAppRuntime()
        let model = AddCredentialModel(
            api: owner, credentialID: credentialID, onAdded: {}, timing: .quick, helper: runtime.helper,
            locale: Locale(identifier: "en_US"), planCheck: { Self.noSubscription })
        await model.load()
        model.pick(.openrouter)
        model.name = "Team"
        model.token = Self.token
        await model.addToken()
        #expect(model.planRefusal ==
            "Without a subscription, Leverage includes 1 API token. Remove one to add another, or see the plans.")
        #expect(Fixtures.calls(owner, .addCredential).isEmpty)
        #expect(model.step == .nameIt)
        #expect(!model.isWorking)
        model.back()
        #expect(model.planRefusal == nil)
    }

    @Test("verified and interrupted logins do not consume a token slot, and Retry excludes its own token")
    func tokenAllowed() async {
        let owner = Fixtures.owner(credentials: CredentialsList(
            credentials: Fixtures.credentials().credentials + [tokenCredential(credentialID)],
            pendingLogins: [PendingLogin(id: UUID(), provider: .gemini, name: "Interrupted", helperRequestID: nil, state: .interrupted)],
            asOfSeq: 4))
        owner.script {
            $0.addCredential = { _, key in
                throw LeverageClientError.refused(Refusal(code: .invalidState, ruleID: nil, reason: nil))
            }
        }
        let runtime = FakeAppRuntime()
        let model = AddCredentialModel(
            api: owner, credentialID: credentialID, onAdded: {}, timing: .quick, helper: runtime.helper,
            locale: Locale(identifier: "en_US"), planCheck: { Self.noSubscription })
        await model.load()
        model.pick(.openrouter)
        model.name = "Team"
        model.token = Self.token
        await model.addToken()
        #expect(model.planRefusal == nil)
        #expect(Fixtures.calls(owner, .addCredential).count == 1)
    }

    /// An owner whose Add answers each token with a check of its own, still
    /// running until `failed` holds that credential's id.
    private func checkingOwner(failed: Locked<Set<UUID>>) -> FakeOwnerAPI {
        let owner = Fixtures.owner(credentials: Fixtures.credentials())
        owner.script {
            $0.addCredential = { request, key in
                .completed(AddCredentialResult(credentialID: request.credentialID, helperRequestID: request.credentialID),
                    key: key.value, command: .addCredential)
            }
            // The check's id is the credential's, so the answer can tell them apart.
            $0.helperRequest = { id, _, _ in
                Fixtures.request(id, state: failed.value.contains(id) ? .failed : .pickedUp, credential: id)
            }
        }
        return owner
    }

    private func tokenModel(
        _ owner: FakeOwnerAPI, id: UUID, adds: UnfinishedTokenAdds,
        planCheck: @escaping @MainActor () async -> PlanEntitlements = { Self.noSubscription }
    ) async -> AddCredentialModel {
        let model = AddCredentialModel(
            api: owner, credentialID: id, onAdded: {}, timing: .quick, helper: FakeAppRuntime().helper,
            locale: Locale(identifier: "en_US"), planCheck: planCheck, tokenAdds: adds)
        await model.load()
        model.pick(.openrouter)
        model.name = "Team \(id.uuidString.prefix(4))"
        model.token = Self.token
        return model
    }

    @Test("an Add token closed while its check runs keeps its slot: the next Add is refused until that check fails (FR-193)")
    func tokenClosedMidCheckHoldsItsSlot() async throws {
        let failed = Locked<Set<UUID>>([])
        let owner = checkingOwner(failed: failed)
        let adds = UnfinishedTokenAdds()
        let first = UUID()
        let a = await tokenModel(owner, id: first, adds: adds)
        let running = Task { await a.addToken() }
        for _ in 0..<2_000 where Fixtures.calls(owner, .addCredential).isEmpty { await Task.yield() }
        #expect(Fixtures.calls(owner, .addCredential).count == 1)
        a.cancel()
        await running.value

        let b = await tokenModel(owner, id: UUID(), adds: adds)
        await b.addToken()
        #expect(b.planRefusal ==
            "Without a subscription, Leverage includes 1 API token. Remove one to add another, or see the plans.")
        #expect(Fixtures.calls(owner, .addCredential).count == 1, "the closed pop-up's token is still being checked")
        #expect(b.step == .nameIt)

        failed.update { $0.insert(first) }
        let again = Task { await b.addToken() }
        for _ in 0..<2_000 where Fixtures.calls(owner, .addCredential).count < 2 { await Task.yield() }
        #expect(b.planRefusal == nil)
        #expect(Fixtures.calls(owner, .addCredential).count == 2, "the failed check gave its slot back")
        b.cancel()
        await again.value
    }

    @Test("two Add token presses at once are counted one at a time, so only one takes the last slot (FR-193)")
    func tokenAddsCountedOneAtATime() async {
        let owner = checkingOwner(failed: Locked([]))
        let adds = UnfinishedTokenAdds()
        // Reading the plan yields, so that without one-at-a-time both would
        // count before either is sent.
        let slowPlan: @MainActor () async -> PlanEntitlements = {
            for _ in 0..<20 { await Task.yield() }
            return Self.noSubscription
        }
        let a = await tokenModel(owner, id: UUID(), adds: adds, planCheck: slowPlan)
        let b = await tokenModel(owner, id: UUID(), adds: adds, planCheck: slowPlan)
        let first = Task { await a.addToken() }
        let second = Task { await b.addToken() }
        for _ in 0..<2_000 where a.planRefusal == nil && b.planRefusal == nil { await Task.yield() }
        a.cancel()
        b.cancel()
        await first.value
        await second.value
        #expect(Fixtures.calls(owner, .addCredential).count == 1)
        #expect([a.planRefusal, b.planRefusal].compactMap { $0 }.count == 1)
    }

    @Test("a name edited or a pop-up cancelled while the count is read sends nothing")
    func tokenEditedDuringCheck() async {
        let owner = Fixtures.owner(credentials: Fixtures.credentials())
        let runtime = FakeAppRuntime()
        let box = Locked<AddCredentialModel?>(nil)
        let edit = Locked<(@MainActor (AddCredentialModel) -> Void)?>(nil)
        let model = AddCredentialModel(
            api: owner, credentialID: credentialID, onAdded: {}, timing: .quick, helper: runtime.helper,
            locale: Locale(identifier: "en_US"),
            planCheck: {
                if let model = box.value { edit.value?(model) }
                return Self.noSubscription
            })
        box.value = model
        await model.load()
        model.pick(.openrouter)
        model.name = "Team"
        model.token = Self.token
        edit.value = { $0.name = "Team \(Self.token)" }
        await model.addToken()
        #expect(Fixtures.calls(owner, .addCredential).isEmpty, "the edited name holds the token")

        model.name = "Team"
        model.token = Self.token
        edit.value = { $0.cancel() }
        await model.addToken()
        #expect(Fixtures.calls(owner, .addCredential).isEmpty, "cancelled while the count was read")
        #expect(!model.isWorking)
    }

    // MARK: the setup assistant

    @Test("a Connect retried in the setup assistant is counted before the next new agent")
    func setupRetryCounted() async {
        let seats = Locked(Self.seats(count: 2, credential: nil))
        let owner = Fixtures.owner(seats: seats.value, credentials: SetupFixtures.twoLogins, board: SetupFixtures.board([]))
        let calls = Locked(0)
        owner.script {
            $0.seats = { seats.value }
            $0.connectSeat = { request, key in
                let call = calls.update { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 { throw URLError(.notConnectedToInternet) }
                seats.update { list in
                    list = SeatsList(
                        seats: list.seats + [Fixtures.seat(UUID(), name: request.name, credential: nil, run: .running)],
                        asOfSeq: list.asOfSeq + 1)
                }
                return .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat)
            }
        }
        let setup = SetupModel(api: owner, store: FakeSetupProgressStore(stored: .notChosen))
        await setup.load()
        let model = SetupAssistantModel(
            setup: setup, api: owner, helper: FakeAppRuntime().helper, navigator: Navigator(), timing: .quick,
            planCheck: { Self.noSubscription })
        await model.startAgents()
        #expect(calls.value == 1)
        await model.startAgents()
        #expect(calls.value == 2, "the retry connects the third agent and the fourth is refused")
        #expect(model.agentRefusedByPlan)
        #expect(seats.value.seats.filter { $0.removedAt == nil }.count == 3)
    }

    @Test("Start agents in the setup assistant obeys the same count, and See plans leaves for the Subscription page")
    func setupAgentsCounted() async {
        let seats = Locked(Self.seats(count: 2, credential: nil))
        let owner = Fixtures.owner(seats: seats.value, credentials: SetupFixtures.twoLogins, board: SetupFixtures.board([]))
        owner.script {
            $0.seats = { seats.value }
            $0.connectSeat = { request, key in
                seats.update { list in
                    list = SeatsList(
                        seats: list.seats + [Fixtures.seat(UUID(), name: request.name, credential: nil, run: .running)],
                        asOfSeq: list.asOfSeq + 1)
                }
                return .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat)
            }
        }
        let setup = SetupModel(api: owner, store: FakeSetupProgressStore(stored: .notChosen))
        await setup.load()
        let navigator = Navigator()
        let model = SetupAssistantModel(
            setup: setup, api: owner, helper: FakeAppRuntime().helper, navigator: navigator, timing: .quick,
            planCheck: { Self.noSubscription })
        let unconnected = model.agentRows.filter { !$0.isConnected }.count
        #expect(unconnected == 2)
        await model.startAgents()
        #expect(Fixtures.calls(owner, .connectSeat).count == 1)
        #expect(model.agentRefusedByPlan)
        #expect(model.agentFailure?.hasPrefix("Without a subscription, Leverage includes up to 3 agents.") == true)
        model.seePlans()
        #expect(navigator.place == .subscription)
    }

    // MARK: what the screens show

    @Test("over the count, Agents and Credentials show how many there are beside Over your plan's N; at or under it nothing (FR-194)")
    func overCount() {
        let none = Self.noSubscription
        #expect(none.overCount(.agents, count: 5) == PlanOverCount(count: 5, limit: 3))
        #expect(none.overCount(.agents, count: 3) == nil)
        #expect(none.overCount(.apiTokens, count: 2) == PlanOverCount(count: 2, limit: 1))

        let tokens = OverPlanCountNote(feature: .apiTokens, over: PlanOverCount(count: 2, limit: 1))
        #expect(tokens.countText == "2 API tokens")
        #expect(tokens.overText == "Over your plan's 1")
        #expect(tokens.spokenText == "2 API tokens. Over your plan's 1")
        let agents = OverPlanCountNote(feature: .agents, over: PlanOverCount(count: 5, limit: 3))
        #expect(agents.countText == "5 agents")
        #expect(agents.overText == "Over your plan's 3")
        #expect(SubscriptionCopy.held(.agents, count: 1) == "1 agent")
        #expect(SubscriptionCopy.held(.apiTokens, count: 1) == "1 API token")
        for text in [tokens.spokenText, agents.spokenText] {
            #expect(!text.lowercased().contains("account"), "FR-025")
            #expect(BannedTerms.found(in: text).isEmpty)
        }
        #expect(Fixtures.draws(tokens, width: 240, height: 40))
        #expect(Fixtures.draws(agents, width: 240, height: 40))
    }

    @Test("the locked panel draws the feature's name, says the plan doesn't include it, and See plans opens the page")
    func lockedPanel() {
        let opened = Locked(0)
        let panel = LockedFeaturePanel(name: "Analytics", seePlans: { opened.update { $0 += 1 } })
        #expect(Fixtures.draws(panel, width: 600, height: 400))
        panel.seePlans()
        #expect(opened.value == 1)
    }

    @Test("plan cards and the Subscription page list the feature lines before the plan's own lines (FR-191)")
    func featureLinesFirst() {
        let plans = Self.list().plans
        #expect(plans[0].cardLines == ["Up to 8 agents", "Up to 5 API tokens", "Chat and delegation", "Everything in Leverage"])
        #expect(SubscriptionCopy.includesLine(.plus, plans: plans)
            == "Up to 8 agents, Up to 5 API tokens, Chat and delegation, Everything in Leverage")
    }
}
