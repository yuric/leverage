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
            service: service, notifier: FakeNotifier(), clock: clock, account: FakeSubscriptionStore.account)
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

    @Test("a subscription not yet heard from the service applies no feature, not No subscription's, until it answers")
    func unknownSubscriptionLimitsNothing() async throws {
        let store = FakeSubscriptionStore()
        store.heard.value = false
        let service = FakeSubscriptionService()
        service.plansAnswer.value = .success(Self.list())
        let subscription = SubscriptionModel(
            store: store, plansStore: FakeSubscriptionPlansStore(list: Self.list()), service: service,
            notifier: FakeNotifier(), clock: Self.clock, account: FakeSubscriptionStore.account)
        #expect(subscription.entitlements == .unlimited)
        #expect(subscription.entitlements.isEnabled(.chat) && subscription.entitlements.isEnabled(.analytics))
        service.answer(.none)
        #expect(await subscription.refresh())
        #expect(subscription.entitlements == Self.noSubscription, "No subscription once the service says so")
        // The first answer is kept though it equals the placeholder: the
        // next launch, offline, knows it.
        let reopened = SubscriptionModel(
            store: store, plansStore: FakeSubscriptionPlansStore(list: Self.list()), service: FakeSubscriptionService(),
            notifier: FakeNotifier(), clock: Self.clock, account: FakeSubscriptionStore.account)
        #expect(reopened.entitlements == Self.noSubscription)
        #expect(!reopened.entitlements.isEnabled(.chat) && !reopened.entitlements.isEnabled(.analytics))
    }

    @Test("a list never read, or a build with no subscription service, limits nothing")
    func failsOpen() {
        #expect(Self.subscription(list: nil).entitlements == .unlimited)
        let service = FakeSubscriptionService()
        service.available.value = false
        #expect(Self.subscription(service: service).entitlements == .unlimited)
        let model = SubscriptionModel(
            store: FakeSubscriptionStore(), plansStore: FakeSubscriptionPlansStore(list: Self.list()),
            service: NoSubscriptionService(), notifier: FakeNotifier(), clock: Self.clock, account: nil)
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
        #expect(resolved?.limit(.agents) == 8)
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
        #expect(await model.entitlementsForCount()?.limit(.agents) == 3)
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

    // MARK: two Add token pop-ups and the last API token

    // Every test here drives two Add token pop-ups and one free slot, A
    // pressed first and B second, against `TokenServer`, with suspension
    // points the test opens (no sleeps). Each row of the tables on
    // `UnfinishedTokenAdds` has a case below.

    private static let oneTokenRefusal = SubscriptionCopy.countRefusal(.apiTokens, limit: 1, planName: nil)

    /// The reads Add token makes to count, around which a test changes what
    /// the server holds; `beforeCount` changes it before Add is pressed.
    enum CountRead: String, Sendable, CaseIterable, CustomTestStringConvertible {
        case beforeCount, beforeCheckRead, afterCheckRead, beforeListRead, afterListRead
        var testDescription: String { rawValue }
    }

    /// A suspension point a test controls: `pass()` waits there until
    /// `open()`; `isReached` says whether anything has arrived.
    final class Gate: Sendable {
        private struct State {
            var isOpen = false
            var arrivals = 0
            var waiting: [CheckedContinuation<Void, Never>] = []
        }
        private let state = Locked(State())

        var isReached: Bool { state.value.arrivals > 0 }

        func pass() async {
            await withCheckedContinuation { (arrival: CheckedContinuation<Void, Never>) in
                let goOn = state.update { state -> Bool in
                    state.arrivals += 1
                    if !state.isOpen { state.waiting.append(arrival) }
                    return state.isOpen
                }
                if goOn { arrival.resume() }
            }
        }

        func open() {
            let waiting = state.update { state -> [CheckedContinuation<Void, Never>] in
                state.isOpen = true
                defer { state.waiting = [] }
                return state.waiting
            }
            waiting.forEach { $0.resume() }
        }
    }

    /// Waits, bounded, until `gate` is reached.
    private func reached(_ gate: Gate) async -> Bool {
        await ShellFixtures.eventually(timeout: .seconds(10)) { gate.isReached }
    }

    /// The local server of these tests. An Add it takes starts a check, whose
    /// helper request id is the credential's, running until `end`, and is
    /// recorded under its key. An Add sent again under a key it recorded is
    /// answered from the record; under a key whose first call is still in
    /// its transaction, it waits for that call, as the workspace lock makes
    /// it. A token whose check passed is in the credential list. One change
    /// can be armed to happen at one read of the count.
    final class TokenServer: Sendable {
        /// What a call that runs Add does. `inFlight` loses the connection
        /// while its transaction is open, until `endInFlight`. `takenThen`
        /// commits, loses its answer, and the transport's next attempt under
        /// the same key gets `code` before the server looks the key up.
        /// `beforeLookup` gets `code` with nothing run.
        enum AddFate: Sendable, Equatable {
            case answered, answerLost, unreadable, strangeStatus, pending, refused, refusedAnswerLost,
                 rolledBack, malformed, neverArrived, inFlight
            case takenThen(TransportErrorCode)
            case beforeLookup(TransportErrorCode)
        }

        /// What fails an Add sent again before the server looks at its key.
        enum Fault: Sendable { case beforeLookup(TransportErrorCode), noAnswer, unreadable }

        private enum Record: Sendable { case completed, pending, refused }

        struct Sent: Sendable, Equatable {
            let credentialID: UUID
            let key: String
        }

        let owner = Fixtures.owner(credentials: Fixtures.credentials())
        let checks = Locked<[UUID: HelperRequestState]>([:])
        /// The calls that run Add for each credential, in order; a
        /// credential with none left is refused, so that its press returns.
        let fates = Locked<[UUID: [AddFate]]>([:])
        /// Where a taken Add of a credential waits before it is answered.
        let addGates = Locked<[UUID: Gate]>([:])
        /// One fault for the next Add sent again under a key already sent.
        let fault = Locked<Fault?>(nil)
        let sent = Locked<[Sent]>([])
        /// How many times the record of a key was read, and whether that read fails.
        let recordReads = Locked(0)
        let recordReadFails = Locked(false)
        private let records = Locked<[String: (UUID, Record)]>([:])
        private let inFlight = Locked<[String: (UUID, Gate)]>([:])
        private let armed = Locked<(CountRead, @Sendable () -> Void)?>(nil)

        init() {
            owner.script { answers in
                answers.credentials = { [self] in
                    reached(.beforeListRead)
                    let passed = checks.value.filter { $0.value == .finished }.keys.sorted { $0.uuidString < $1.uuidString }
                    let list = CredentialsList(
                        credentials: Fixtures.credentials().credentials + passed.enumerated().map { index, id in
                            CredentialWithReading(
                                credential: Credential(id: id, kind: .apiToken, provider: .openrouter,
                                    name: "Token \(index)", position: 3 + index),
                                reading: nil)
                        },
                        asOfSeq: 4)
                    reached(.afterListRead)
                    return list
                }
                answers.helperRequest = { [self] id, _, _ in
                    reached(.beforeCheckRead)
                    let state = checks.value[id] ?? .pickedUp
                    reached(.afterCheckRead)
                    return Fixtures.request(id, state: state, credential: id)
                }
                answers.addCredential = { [self] request, key in try await add(request, key: key) }
                // get_owner_command, from the record.
                answers.command = { [self] key in
                    recordReads.update { $0 += 1 }
                    if recordReadFails.value { throw URLError(.networkConnectionLost) }
                    guard let (id, record) = records.value[key.value] else {
                        throw TransportError(code: .notFound, message: "No command was sent under this key")
                    }
                    switch record {
                    case .completed:
                        let result: JSONValue = .object([
                            "credential_id": .string(id.uuidString.lowercased()),
                            "helper_request_id": .string(id.uuidString.lowercased()),
                        ])
                        return .completed(result, key: key.value, command: .addCredential)
                    case .pending: return .pending(key: key.value, command: .addCredential)
                    case .refused:
                        return .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value, command: .addCredential)
                    }
                }
            }
        }

        private func add(_ request: AddCredentialRequest, key: IdempotencyKey) async throws
            -> CommandOutcome<AddCredentialResult> {
            let id = request.credentialID
            let again = sent.update { sent -> Bool in
                defer { sent.append(Sent(credentialID: id, key: key.value)) }
                return sent.contains { $0.key == key.value }
            }
            if again, let fault = fault.update({ fault -> Fault? in
                defer { fault = nil }
                return fault
            }) {
                switch fault {
                case .beforeLookup(let code): throw TransportError(code: code, message: "Answered before the key")
                case .noAnswer: throw URLError(.networkConnectionLost)
                case .unreadable: throw LeverageClientError.invalidBody
                }
            }
            if let (_, gate) = inFlight.value[key.value] { await gate.pass() }
            if let (_, record) = records.value[key.value] { return try answer(record, id: id, key: key) }
            let fate = fates.update { fates -> AddFate in
                guard var left = fates[id], !left.isEmpty else { return .refused }
                defer { fates[id] = left }
                return left.removeFirst()
            }
            switch fate {
            case .refused, .refusedAnswerLost:
                records.update { $0[key.value] = (id, .refused) }
                if fate == .refusedAnswerLost { throw URLError(.timedOut) }
                return try answer(.refused, id: id, key: key)
            case .rolledBack: throw TransportError(code: .invalid, message: "That credential id is taken")
            case .malformed: throw TransportError(code: .malformed, message: "The body is not JSON")
            case .beforeLookup(let code): throw TransportError(code: code, message: "Answered before the key")
            case .takenThen(let code):
                take(id, key: key.value)
                throw TransportError(code: code, message: "Answered before the key")
            case .neverArrived: throw URLError(.networkConnectionLost)
            case .inFlight:
                inFlight.update { $0[key.value] = (id, Gate()) }
                throw URLError(.networkConnectionLost)
            case .pending:
                records.update { $0[key.value] = (id, .pending) }
                return .pending(key: key.value, command: .addCredential)
            case .answered, .answerLost, .unreadable, .strangeStatus:
                take(id, key: key.value)
                if let gate = addGates.value[id] { await gate.pass() }
                switch fate {
                case .answerLost: throw URLError(.timedOut)
                case .unreadable: throw LeverageClientError.invalidBody
                case .strangeStatus: throw LeverageClientError.unexpectedStatus(502)
                default: return try answer(.completed, id: id, key: key)
                }
            }
        }

        private func take(_ id: UUID, key: String) {
            checks.update { $0[id] = .pickedUp }
            records.update { $0[key] = (id, .completed) }
        }

        private func answer(_ record: Record, id: UUID, key: IdempotencyKey) throws -> CommandOutcome<AddCredentialResult> {
            switch record {
            case .completed:
                .completed(AddCredentialResult(credentialID: id, helperRequestID: id), key: key.value, command: .addCredential)
            case .pending: .pending(key: key.value, command: .addCredential)
            case .refused: throw LeverageClientError.refused(Refusal(code: .invalidState, ruleID: nil, reason: nil))
            }
        }

        /// Ends the transactions still open: committed, each Add is taken.
        func endInFlight(committed: Bool) {
            let open = inFlight.update { open -> [String: (UUID, Gate)] in
                defer { open = [:] }
                return open
            }
            for (key, (id, gate)) in open {
                if committed { take(id, key: key) }
                gate.open()
            }
        }

        /// Whether a call sent again waits on an open transaction.
        var isWaitingOnInFlight: Bool { inFlight.value.values.contains { $0.1.isReached } }

        func end(_ id: UUID, _ state: HelperRequestState) { checks.update { $0[id] = state } }

        func at(_ read: CountRead, _ change: @escaping @Sendable () -> Void) { armed.value = (read, change) }

        var isArmed: Bool { armed.value != nil }

        /// How many calls sent Add for `id`.
        func sends(_ id: UUID) -> Int { sent.value.filter { $0.credentialID == id }.count }

        private func reached(_ read: CountRead) {
            let change = armed.update { slot -> (@Sendable () -> Void)? in
                guard let (at, change) = slot, at == read else { return nil }
                slot = nil
                return change
            }
            change?()
        }
    }

    /// The app's record of unfinished Add token presses, on a clock that
    /// stands still: these tests happen while the helper still keeps the
    /// pasted token. On the real clock a test that a parallel run keeps
    /// waiting on the main actor for more than the token's 60 seconds
    /// crosses the bound it does not test, and Add is settled by reading its
    /// record instead of being sent again. The bound has its own test.
    private static func addsWithinTheTokensLifetime() -> UnfinishedTokenAdds {
        let now = ContinuousClock.now
        return UnfinishedTokenAdds(now: { now })
    }

    private func tokenModel(
        _ owner: FakeOwnerAPI, id: UUID = UUID(), adds: UnfinishedTokenAdds, helper: FakeAppRuntime = FakeAppRuntime(),
        planCheck: @escaping @MainActor () async -> PlanEntitlements = { Self.noSubscription }
    ) async -> AddCredentialModel {
        let model = AddCredentialModel(
            api: owner, credentialID: id, onAdded: {}, timing: .quick, helper: helper.helper,
            locale: Locale(identifier: "en_US"), planCheck: planCheck, tokenAdds: adds)
        await model.load()
        model.pick(.openrouter)
        model.name = "Team \(id.uuidString.prefix(4))"
        model.token = Self.token
        return model
    }

    /// Add token pressed in pop-up A, which is closed while its Add is on
    /// its way, so that only the count reads its check from then on.
    private func firstAddClosed(_ server: TokenServer, adds: UnfinishedTokenAdds) async throws -> UUID {
        let id = UUID()
        let first = await tokenModel(server.owner, id: id, adds: adds)
        let gate = Gate()
        server.fates.update { $0[id] = [.answered] }
        server.addGates.update { $0[id] = gate }
        defer { gate.open() }
        let running = Task { await first.addToken() }
        try #require(await reached(gate))
        first.cancel()
        gate.open()
        await running.value
        #expect(server.sends(id) == 1)
        return id
    }

    /// Presses Add token in pop-up B, once it is open, after ending A's
    /// check at `read`. B's own Add is refused by the server, so that the
    /// press returns; `server.sends(b.credentialID)` says whether it was
    /// admitted.
    private func pressSecond(
        _ server: TokenServer, adds: UnfinishedTokenAdds, ending first: UUID? = nil,
        as state: HelperRequestState = .finished, at read: CountRead = .beforeCount
    ) async -> AddCredentialModel {
        let second = await tokenModel(server.owner, adds: adds)
        if let first {
            if read == .beforeCount { server.end(first, state) } else { server.at(read) { server.end(first, state) } }
        }
        await second.addToken()
        #expect(!server.isArmed, "the change happened at its read")
        return second
    }

    /// Whether B was admitted, which its refusal and its Add agree on.
    private func admitted(_ second: AddCredentialModel, _ server: TokenServer) -> Bool {
        let sent = server.sends(second.credentialID) > 0
        #expect((second.planRefusal == nil) == sent)
        if !sent { #expect(second.planRefusal == Self.oneTokenRefusal) }
        return sent
    }

    @Test("an Add token closed while its check runs keeps its slot until that check ends (FR-193)")
    func tokenClosedMidCheckHoldsItsSlot() async throws {
        let server = TokenServer()
        let adds = Self.addsWithinTheTokensLifetime()
        let first = try await firstAddClosed(server, adds: adds)
        let refused = await pressSecond(server, adds: adds)
        #expect(!admitted(refused, server), "the closed pop-up's token is still being checked")
        #expect(refused.step == .nameIt)

        let again = await pressSecond(server, adds: adds, ending: first, as: .failed)
        #expect(admitted(again, server), "the failed check gave its slot back")
    }

    @Test("a check that passes while the next Add token counts is counted at every read (FR-193)",
          arguments: CountRead.allCases)
    func passedCheckStaysCounted(_ read: CountRead) async throws {
        let server = TokenServer()
        let adds = Self.addsWithinTheTokensLifetime()
        let first = try await firstAddClosed(server, adds: adds)
        let second = await pressSecond(server, adds: adds, ending: first, as: .finished, at: read)
        #expect(!admitted(second, server))
    }

    @Test("a failed check frees its slot for a count that reads it ended, not one that read it running (FR-193)",
          arguments: [CountRead.beforeCount, .beforeCheckRead, .afterCheckRead])
    func failedCheckFreesItsSlot(_ read: CountRead) async throws {
        let server = TokenServer()
        let adds = Self.addsWithinTheTokensLifetime()
        let first = try await firstAddClosed(server, adds: adds)
        let second = await pressSecond(server, adds: adds, ending: first, as: .failed, at: read)
        #expect(admitted(second, server) == (read != .afterCheckRead))
    }

    @Test("an Add token on its way to the server holds its slot (FR-193)")
    func addOnItsWayHoldsItsSlot() async throws {
        let server = TokenServer()
        let adds = Self.addsWithinTheTokensLifetime()
        let id = UUID()
        let first = await tokenModel(server.owner, id: id, adds: adds)
        let gate = Gate()
        server.fates.update { $0[id] = [.answered] }
        server.addGates.update { $0[id] = gate }
        defer { gate.open() }
        let running = Task { await first.addToken() }
        try #require(await reached(gate))
        let second = await pressSecond(server, adds: adds)
        #expect(!admitted(second, server))
        first.cancel()
        gate.open()
        await running.value
    }

    /// How A's own Add ended, a row of the tables on `UnfinishedTokenAdds`.
    /// The pop-up is closed after it.
    enum FirstAnswer: String, Sendable, CaseIterable, CustomTestStringConvertible {
        case cancelledBeforeSending, helperNotRunning, answered, refused, invalid, malformed, pending,
             unreadableBody, unreadableStatus, noAnswer
        var testDescription: String { rawValue }

        var fate: TokenServer.AddFate? {
            switch self {
            case .cancelledBeforeSending, .helperNotRunning: nil
            case .answered: .answered
            case .refused: .refused
            case .invalid: .rolledBack
            case .malformed: .malformed
            case .pending: .pending
            case .unreadableBody: .unreadable
            case .unreadableStatus: .strangeStatus
            case .noAnswer: .answerLost
            }
        }

        /// Whether B finds the slot free.
        var frees: Bool {
            switch self {
            case .cancelledBeforeSending, .helperNotRunning, .refused, .invalid, .malformed: true
            case .answered, .pending, .unreadableBody, .unreadableStatus, .noAnswer: false
            }
        }
    }

    /// Presses Add token in pop-up A, whose Add the server meets with
    /// `fate`, and closes it.
    private func firstPressed(
        _ server: TokenServer, id: UUID, adds: UnfinishedTokenAdds, fate: TokenServer.AddFate?,
        runtime: FakeAppRuntime = FakeAppRuntime(), cancelWhileCounting: Bool = false
    ) async throws {
        let box = Locked<AddCredentialModel?>(nil)
        let first = await tokenModel(server.owner, id: id, adds: adds, helper: runtime, planCheck: {
            if cancelWhileCounting { box.value?.cancel() }
            return Self.noSubscription
        })
        box.value = first
        if let fate { server.fates.update { $0[id] = [fate] } }
        if fate == .answered {
            // Closed while the answer is on its way, so that A does not
            // follow its check.
            let gate = Gate()
            server.addGates.update { $0[id] = gate }
            defer { gate.open() }
            let running = Task { await first.addToken() }
            try #require(await reached(gate))
            first.cancel()
            gate.open()
            await running.value
        } else {
            await first.addToken()
            first.cancel()
        }
        #expect(server.sends(id) == (fate == nil ? 0 : 1))
    }

    @Test("Add token frees its slot only on an answer that says the server did not take it (FR-193)",
          arguments: FirstAnswer.allCases)
    func firstAnswerHoldsOrFrees(_ row: FirstAnswer) async throws {
        let server = TokenServer()
        let adds = Self.addsWithinTheTokensLifetime()
        let runtime = FakeAppRuntime()
        if row == .helperNotRunning { runtime.fakeHelper.sendFailure.value = URLError(.cannotConnectToHost) }
        try await firstPressed(server, id: UUID(), adds: adds, fate: row.fate, runtime: runtime,
                               cancelWhileCounting: row == .cancelledBeforeSending)
        let second = await pressSecond(server, adds: adds)
        #expect(admitted(second, server) == row.frees)
    }

    /// The error bodies the server can give before it looks the key up:
    /// every transport code but `invalid` and `malformed`.
    nonisolated static let beforeLookupCodes = TransportErrorCode.allCases.filter { $0 != .invalid && $0 != .malformed }

    @Test("an Add the server took keeps its slot when the transport's next attempt is answered before the key (FR-193)",
          arguments: beforeLookupCodes)
    func takenThenAnsweredBeforeTheKey(_ code: TransportErrorCode) async throws {
        let server = TokenServer()
        let adds = Self.addsWithinTheTokensLifetime()
        let id = UUID()
        try await firstPressed(server, id: id, adds: adds, fate: .takenThen(code))
        let second = await pressSecond(server, adds: adds)
        #expect(!admitted(second, server), "A was taken and its check runs")

        // Nothing ran: sending A again settles it.
        let fresh = TokenServer()
        let freshAdds = Self.addsWithinTheTokensLifetime()
        let other = UUID()
        let first = await tokenModel(fresh.owner, id: other, adds: freshAdds)
        fresh.fates.update { $0[other] = [.beforeLookup(code), .rolledBack] }
        await first.addToken()
        first.cancel()
        let later = await pressSecond(fresh, adds: freshAdds)
        #expect(admitted(later, fresh), "sending A again was answered invalid: never taken")
        #expect(fresh.sends(other) == 2)
    }

    @Test("a 503 after a lost answer reaches the app as an answer that does not settle the Add (FR-193)")
    func transportRetryAnsweredBeforeTheKey() async throws {
        let host = "add-token-retry.test"
        let session = StubURLProtocol.session(host: host, answers: [
            .failure(.networkConnectionLost),
            .init(status: 503, json: #"{"error":{"code":"service_unavailable","message":"Service Unavailable"}}"#),
        ])
        let client = OwnerClient(transport: HTTPTransport(
            baseURL: URL(string: "http://\(host):3000")!, token: "made-up-session",
            session: session, retry: RetryPolicy(attempts: 3, pause: .zero)))
        let key = IdempotencyKey()
        let request = AddCredentialRequest(
            credentialID: UUID(), kind: .apiToken, provider: .openrouter, name: "Team",
            maskedLabel: MaskedLabel.forToken(Self.token), model: "anthropic/claude-opus-5.5", runSpendCeiling: "2.00")
        do {
            _ = try await client.addCredential(request, key: key)
            Issue.record("the 503 was not thrown")
        } catch {
            #expect((error as? TransportError)?.code == .serviceUnavailable)
            #expect(!UnfinishedTokenAdds.notTaken(by: error))
        }
        let sent = StubURLProtocol.requests(host: host)
        #expect(sent.count == 2)
        #expect(sent.allSatisfy { $0.header("Idempotency-Key") == key.value })
    }

    @Test("only a refusal, invalid or malformed answer says an Add was not taken (FR-193)")
    func notTakenAnswers() {
        #expect(UnfinishedTokenAdds.notTaken(by: LeverageClientError.refused(
            Refusal(code: .duplicateName, ruleID: nil, reason: nil))))
        for code in TransportErrorCode.allCases {
            #expect(UnfinishedTokenAdds.notTaken(by: TransportError(code: code, message: "")) ==
                (code == .invalid || code == .malformed), "\(code)")
        }
        for error: any Error in [
            URLError(.timedOut), LeverageClientError.invalidBody, LeverageClientError.unexpectedStatus(500),
            LeverageClientError.unexpectedStatus(429), LeverageClientError.pending(.addCredential),
        ] {
            #expect(!UnfinishedTokenAdds.notTaken(by: error), "\(error)")
        }
    }

    /// A's answer did not settle it, and B's count, while the helper still
    /// keeps A's token, sends A's Add again under its key.
    enum SentAgain: String, Sendable, CaseIterable, CustomTestStringConvertible {
        case recordedTaken, recordedTakenCheckFailed, recordedTakenCheckPassed, recordedRefused, recordedPending,
             neverRanThenTaken, neverRanThenRolledBack, inFlightCommits, inFlightRollsBack,
             againUnauthenticated, againServiceUnavailable, againWorkspaceLocked, againNoAnswer, againUnreadable
        var testDescription: String { rawValue }

        var fates: [TokenServer.AddFate] {
            switch self {
            case .recordedTaken, .recordedTakenCheckFailed, .recordedTakenCheckPassed, .againUnauthenticated,
                 .againServiceUnavailable, .againWorkspaceLocked, .againNoAnswer, .againUnreadable: [.answerLost]
            case .recordedRefused: [.refusedAnswerLost]
            case .recordedPending: [.pending]
            case .neverRanThenTaken: [.neverArrived, .answered]
            case .neverRanThenRolledBack: [.neverArrived, .rolledBack]
            case .inFlightCommits: [.inFlight]
            case .inFlightRollsBack: [.inFlight, .rolledBack]
            }
        }

        var fault: TokenServer.Fault? {
            switch self {
            case .againUnauthenticated: .beforeLookup(.unauthenticated)
            case .againServiceUnavailable: .beforeLookup(.serviceUnavailable)
            case .againWorkspaceLocked: .beforeLookup(.workspaceLocked)
            case .againNoAnswer: .noAnswer
            case .againUnreadable: .unreadable
            default: nil
            }
        }

        var frees: Bool {
            switch self {
            case .recordedTakenCheckFailed, .recordedRefused, .neverRanThenRolledBack, .inFlightRollsBack: true
            default: false
            }
        }
    }

    @Test("an unsettled Add token is settled by sending it again under its key while the helper keeps its token (FR-193)",
          arguments: SentAgain.allCases)
    func unsettledAddSentAgain(_ row: SentAgain) async throws {
        let server = TokenServer()
        let adds = Self.addsWithinTheTokensLifetime()
        let id = UUID()
        let first = await tokenModel(server.owner, id: id, adds: adds)
        server.fates.update { $0[id] = row.fates }
        await first.addToken()
        #expect(first.failure != nil || row == .recordedPending)
        first.cancel()
        if row == .recordedTakenCheckFailed { server.end(id, .failed) }
        if row == .recordedTakenCheckPassed { server.end(id, .finished) }
        server.fault.value = row.fault

        let second: AddCredentialModel
        if row == .inFlightCommits || row == .inFlightRollsBack {
            // B's count waits for A's open transaction, as the workspace
            // lock makes it, and is answered once it ends.
            second = await tokenModel(server.owner, adds: adds)
            let pressed = Task { await second.addToken() }
            let waited = await ShellFixtures.eventually(timeout: .seconds(10)) { server.isWaitingOnInFlight }
            server.endInFlight(committed: row == .inFlightCommits)
            await pressed.value
            #expect(waited, "B's count waited for A's transaction")
        } else {
            second = await pressSecond(server, adds: adds)
        }
        #expect(admitted(second, server) == row.frees)
        #expect(server.sends(id) >= 2, "B's count sent A's Add again under its key")
        #expect(server.recordReads.value == 0)

        if row.fault != nil {
            // The key was kept: a later count settles it.
            server.end(id, .failed)
            let later = await pressSecond(server, adds: adds)
            #expect(admitted(later, server), "the Add sent again found A's check ended")
        }
    }

    /// A's answer did not settle it, and B counts once the helper may have
    /// let A's token go, so B reads the record of A's key instead.
    enum RecordRead: String, Sendable, CaseIterable, CustomTestStringConvertible {
        case justBeforeTheBound, noRecord, recordedTaken, recordedTakenCheckFailed, recordedRefused, recordedPending,
             readFails
        var testDescription: String { rawValue }

        var fates: [TokenServer.AddFate] {
            switch self {
            case .justBeforeTheBound: [.neverArrived, .rolledBack]
            case .noRecord: [.neverArrived, .answered]
            case .recordedTaken, .recordedTakenCheckFailed, .readFails: [.answerLost]
            case .recordedRefused: [.refusedAnswerLost]
            case .recordedPending: [.pending]
            }
        }

        var frees: Bool {
            switch self {
            case .justBeforeTheBound, .noRecord, .recordedTakenCheckFailed, .recordedRefused: true
            case .recordedTaken, .recordedPending, .readFails: false
            }
        }
    }

    @Test("past the helper's hold on the pasted token, an unsettled Add token is settled by reading its key's record (FR-193)",
          arguments: RecordRead.allCases)
    func unsettledAddPastTheTokensLifetime(_ row: RecordRead) async throws {
        let server = TokenServer()
        let start = ContinuousClock.now
        let clock = Locked(start)
        let adds = UnfinishedTokenAdds(now: { clock.value })
        let id = UUID()
        let first = await tokenModel(server.owner, id: id, adds: adds)
        server.fates.update { $0[id] = row.fates }
        await first.addToken()
        first.cancel()
        if row == .recordedTakenCheckFailed { server.end(id, .failed) }
        server.recordReadFails.value = row == .readFails
        let lifetime = LocalHelperMessage.pastedTokenLifetime
        clock.value = start + (row == .justBeforeTheBound ? lifetime - .milliseconds(1) : lifetime)

        let second = await pressSecond(server, adds: adds)
        #expect(admitted(second, server) == row.frees)
        if row == .justBeforeTheBound {
            #expect(server.sends(id) == 2, "the helper still keeps the token: A is sent again")
            #expect(server.recordReads.value == 0)
        } else {
            #expect(server.sends(id) == 1, "A is not sent again once its token may be gone")
            #expect(server.recordReads.value == 1)
        }
    }

    @Test("two Add token presses at once are counted one at a time, so only one takes the last slot (FR-193)")
    func tokenAddsCountedOneAtATime() async throws {
        let server = TokenServer()
        let adds = Self.addsWithinTheTokensLifetime()
        let firstPlan = Gate()
        let planReads = Locked(0)
        let plan: @MainActor () async -> PlanEntitlements = {
            let read = planReads.update { count -> Int in
                count += 1
                return count
            }
            if read == 1 { await firstPlan.pass() }
            return Self.noSubscription
        }
        let aID = UUID()
        let a = await tokenModel(server.owner, id: aID, adds: adds, planCheck: plan)
        let b = await tokenModel(server.owner, adds: adds, planCheck: plan)
        // A's Add waits at a gate of its own; an Add of B is refused at once.
        let aAdd = Gate()
        server.fates.update { $0[aID] = [.answered] }
        server.addGates.update { $0[aID] = aAdd }
        defer {
            firstPlan.open()
            aAdd.open()
        }
        let first = Task { await a.addToken() }
        try #require(await reached(firstPlan))
        let second = Task { await b.addToken() }
        let queued = await ShellFixtures.eventually(timeout: .seconds(10)) { adds.queued == 1 || planReads.value > 1 }
        #expect(queued && adds.queued == 1, "the second press waits for the first count")
        #expect(planReads.value == 1)
        firstPlan.open()
        await second.value
        #expect(!admitted(b, server))
        #expect(await reached(aAdd))
        a.cancel()
        aAdd.open()
        await first.value
        #expect(a.planRefusal == nil)
        #expect(server.sends(aID) == 1)
    }

    @Test("a name, model or ceiling edited, or a pop-up cancelled, while the count is read sends nothing")
    func tokenEditedDuringCheck() async throws {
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
        let offered = model.ceiling
        edit.value = { $0.ceiling = "0.50" }
        await model.addToken()
        #expect(Fixtures.calls(owner, .addCredential).isEmpty, "the ceiling was lowered while the count was read")

        model.ceiling = offered
        let other = try #require(model.tokenModels.first { $0.id != model.tokenModel }).id
        edit.value = { $0.tokenModel = other }
        await model.addToken()
        #expect(Fixtures.calls(owner, .addCredential).isEmpty, "the model was changed while the count was read")

        model.tokenModel = try #require(model.tokenModels.first).id
        model.token = Self.token
        edit.value = { $0.cancel() }
        await model.addToken()
        #expect(Fixtures.calls(owner, .addCredential).isEmpty, "cancelled while the count was read")
        #expect(!model.isWorking)
    }

    // MARK: a session lost during the plan check

    /// A subscription model whose service refuses the hosted session, and
    /// whose app has not yet revoked it: the sign-out is delayed.
    static func refusing(_ which: String) -> SubscriptionModel {
        let service = FakeSubscriptionService()
        if which == "subscription" {
            service.answer.value = .failure(SubscriptionServiceError.signedOut)
        } else {
            service.plansAnswer.value = .failure(SubscriptionServiceError.signedOut)
        }
        return subscription(service: service)
    }

    @Test("Start agents sends no Connect when the plan check finds the session refused, before revocation",
          arguments: ["subscription", "plans"])
    func setupStopsOnRefusal(which: String) async {
        let owner = Fixtures.owner(
            seats: Self.seats(count: 0, credential: nil), credentials: SetupFixtures.twoLogins,
            board: SetupFixtures.board([]))
        owner.script {
            $0.connectSeat = { _, key in .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat) }
        }
        let setup = SetupModel(api: owner, store: FakeSetupProgressStore(stored: .notChosen))
        await setup.load()
        let subscription = Self.refusing(which)
        let model = SetupAssistantModel(
            setup: setup, api: owner, helper: FakeAppRuntime().helper, navigator: Navigator(), timing: .quick,
            planCheck: { await subscription.entitlementsForCount() })
        #expect(model.agentRows.filter { !$0.isConnected }.count == 2)
        await model.startAgents()
        #expect(Fixtures.calls(owner, .connectSeat).isEmpty)
        #expect(!model.isStartingAgents)
    }

    @Test("Connect and Add token send nothing when the plan check finds the session refused")
    func connectAndTokenStopOnRefusal() async {
        let owner = connectOwner(seats: Self.seats(count: 0))
        let connect = ConnectAgentModel(
            api: owner, copy: { _ in }, onConnected: {},
            planCheck: { [subscription = Self.refusing("subscription")] in await subscription.entitlementsForCount() })
        await connect.load()
        connect.name = "First"
        await connect.connect()
        #expect(Fixtures.calls(owner, .connectSeat).isEmpty)

        let tokens = Fixtures.owner(credentials: Fixtures.credentials())
        let add = AddCredentialModel(
            api: tokens, credentialID: credentialID, onAdded: {}, timing: .quick, helper: FakeAppRuntime().helper,
            locale: Locale(identifier: "en_US"),
            planCheck: { [subscription = Self.refusing("plans")] in await subscription.entitlementsForCount() })
        await add.load()
        add.pick(.openrouter)
        add.name = "Team"
        add.token = Self.token
        await add.addToken()
        #expect(Fixtures.calls(tokens, .addCredential).isEmpty)
    }

    /// A roster read that waits, once `paused` is set, until `release`
    /// finishes; `reached` says it is waiting.
    static func pausedRoster(
        _ owner: FakeOwnerAPI, seats: SeatsList
    ) -> (paused: Locked<Bool>, reached: Locked<Bool>, release: AsyncStream<Void>.Continuation) {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let paused = Locked(false)
        let reached = Locked(false)
        owner.script {
            $0.seats = {
                if paused.value {
                    reached.value = true
                    for await _ in gate {}
                }
                return seats
            }
            $0.connectSeat = { _, key in .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat) }
        }
        return (paused, reached, release)
    }

    /// A subscription model whose plan check passes and limits agents, so
    /// the roster is read before each Connect.
    static func counting() -> (SubscriptionModel, FakeSubscriptionService) {
        let service = FakeSubscriptionService()
        service.plansAnswer.value = .success(list())
        return (subscription(service: service), service)
    }

    @Test("Start agents sends no Connect when the session is refused while the roster is read")
    func setupStopsOnRefusalDuringRoster() async throws {
        let seats = Self.seats(count: 0, credential: nil)
        let owner = Fixtures.owner(seats: seats, credentials: SetupFixtures.twoLogins, board: SetupFixtures.board([]))
        let roster = Self.pausedRoster(owner, seats: seats)
        let setup = SetupModel(api: owner, store: FakeSetupProgressStore(stored: .notChosen))
        await setup.load()
        let (subscription, service) = Self.counting()
        let model = SetupAssistantModel(
            setup: setup, api: owner, helper: FakeAppRuntime().helper, navigator: Navigator(), timing: .quick,
            planCheck: { await subscription.entitlementsForCount() }, sessionIsCurrent: { subscription.isCurrent })
        roster.paused.value = true
        let start = Task { await model.startAgents() }
        try #require(await ShellFixtures.eventually { roster.reached.value })
        // A background read is refused; the app has not revoked anything yet.
        service.answer.value = .failure(SubscriptionServiceError.signedOut)
        await subscription.refresh()
        roster.release.finish()
        await start.value
        #expect(Fixtures.calls(owner, .connectSeat).isEmpty)
        #expect(!model.isStartingAgents)
    }

    @Test("Connect sends nothing when the session is refused while the roster is counted")
    func connectStopsOnRefusalDuringRoster() async throws {
        let seats = Self.seats(count: 0)
        let owner = Fixtures.owner(seats: seats)
        let roster = Self.pausedRoster(owner, seats: seats)
        let (subscription, service) = Self.counting()
        let connect = ConnectAgentModel(
            api: owner, copy: { _ in }, onConnected: {},
            planCheck: { await subscription.entitlementsForCount() }, sessionIsCurrent: { subscription.isCurrent })
        await connect.load()
        connect.name = "First"
        roster.paused.value = true
        let sending = Task { await connect.connect() }
        try #require(await ShellFixtures.eventually { roster.reached.value })
        service.answer.value = .failure(SubscriptionServiceError.signedOut)
        await subscription.refresh()
        roster.release.finish()
        await sending.value
        #expect(Fixtures.calls(owner, .connectSeat).isEmpty)
    }

    @Test("Add token sends nothing when the session is refused while the tokens are counted")
    func tokenStopsOnRefusalDuringCount() async throws {
        let list = Fixtures.credentials()
        let tokens = Fixtures.owner(credentials: list)
        let (gate, release) = AsyncStream<Void>.makeStream()
        let paused = Locked(false)
        let reached = Locked(false)
        tokens.script {
            $0.credentials = {
                if paused.value {
                    reached.value = true
                    for await _ in gate {}
                }
                return list
            }
        }
        let service = FakeSubscriptionService()
        service.plansAnswer.value = .success(Self.list())
        let subscription = Self.subscription(service: service)
        let add = AddCredentialModel(
            api: tokens, credentialID: credentialID, onAdded: {}, timing: .quick, helper: FakeAppRuntime().helper,
            locale: Locale(identifier: "en_US"),
            planCheck: { await subscription.entitlementsForCount() }, sessionIsCurrent: { subscription.isCurrent })
        await add.load()
        add.pick(.openrouter)
        add.name = "Team"
        add.token = Self.token
        paused.value = true
        let adding = Task { await add.addToken() }
        try #require(await ShellFixtures.eventually { reached.value })
        service.answer.value = .failure(SubscriptionServiceError.signedOut)
        await subscription.refresh()
        release.finish()
        await adding.value
        #expect(Fixtures.calls(tokens, .addCredential).isEmpty)
    }

    @Test("a sign-out during the transport's pause before resending Add token stops the resend (FR-193)")
    func signOutDuringTransportRetrySendsNoMore() async throws {
        let host = "add-token-sign-out-\(UUID()).test"
        let current = Locked(true)
        let gate = SessionGate()
        // The first send is lost; the owner signs out while the transport
        // waits to send it again, which closes the session's gate.
        let session = StubURLProtocol.session(host: host, scope: nil) { _, _ in
            current.value = false
            gate.close()
            return .failure(.networkConnectionLost)
        }
        let client = OwnerClient(transport: HTTPTransport(
            baseURL: URL(string: "http://\(host):3000")!, token: "made-up-session",
            session: session, retry: RetryPolicy(attempts: 3, pause: .milliseconds(50))).sending(while: gate))
        let tokens = Fixtures.owner(credentials: Fixtures.credentials())
        tokens.script { $0.addCredential = { request, key in try await client.addCredential(request, key: key) } }
        let add = AddCredentialModel(
            api: tokens, credentialID: credentialID, onAdded: {}, timing: .quick, helper: FakeAppRuntime().helper,
            locale: Locale(identifier: "en_US"), sessionIsCurrent: { current.value })
        await add.load()
        add.pick(.openrouter)
        add.name = "Team"
        add.token = Self.token
        await add.addToken()
        #expect(StubURLProtocol.requests(host: host).count == 1, "sent once, never again after the sign-out")
        #expect(add.step != .done)
    }

    @Test("a sign-out while the count is settling earlier Adds sends none of them again (FR-193)")
    func signOutDuringSettlingSendsNothing() async throws {
        let server = TokenServer()
        let adds = Self.addsWithinTheTokensLifetime()
        let five = PlanEntitlements(source: .noSubscription, settings: PlanFeatureSettings([
            .apiTokens: PlanFeatureSetting(enabled: true, limit: 5),
        ]))
        // Two Adds whose answers were lost, settled in this order.
        let earlier = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let later = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
        for id in [earlier, later] {
            let add = await tokenModel(server.owner, id: id, adds: adds, planCheck: { five })
            server.fates.update { $0[id] = [.answerLost] }
            await add.addToken()
            add.cancel()
        }
        let sentBefore = (server.sends(earlier), server.sends(later))
        #expect(sentBefore.1 == 1)

        let current = Locked(true)
        let third = AddCredentialModel(
            api: server.owner, credentialID: UUID(), onAdded: {}, timing: .quick, helper: FakeAppRuntime().helper,
            locale: Locale(identifier: "en_US"), planCheck: { five }, sessionIsCurrent: { current.value },
            tokenAdds: adds)
        await third.load()
        third.pick(.openrouter)
        third.name = "Team third"
        third.token = Self.token
        // The session ends while the count waits for the earlier Add's check.
        server.at(.beforeCheckRead) { current.value = false }
        await third.addToken()
        #expect(!server.isArmed)
        #expect(server.sends(later) == sentBefore.1, "the later Add was not sent again after the sign-out")
        #expect(server.sends(third.credentialID) == 0)
        #expect(third.planRefusal == SubscriptionCopy.signedOut.text)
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
