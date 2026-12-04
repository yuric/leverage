import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageApp
@testable import LeverageKit

/// The subscription service refuses the hosted session (its 401): the app
/// treats it as the account service's own refusal, so this Mac returns to
/// Sign in and locks the workspace. The subscription kept on this Mac
/// belongs to its hosted account: it is hidden while signed out and from
/// any other account, never deleted, and comes back, with the owner's
/// payment notes, when the same account signs in. Any other failure keeps
/// today's behaviour: the kept plan, and the session.
@MainActor
@Suite("Subscription signed out", .serialized)
final class SubscriptionSignedOutTests {
    private var scope = UUID()
    private let host = "subscription-signed-out.test"
    nonisolated private static let grant = "lwg_" + String(repeating: "s", count: 43)
    nonisolated static let first = FakeSubscriptionStore.account
    nonisolated static let second = UUID(uuidString: "0D6E2C1A-7F45-4B8E-9C21-3A5D8E0F1B72")!
    private let localStore = FakeSessionStore()
    private let accountStore = FakeSessionStore()
    private let owner = FakeOwnerAPI()
    private let renews = SubscriptionModelTests.day("2027-02-15")
    private let declined = SubscriptionModelTests.declined

    /// The account host's state: who each bearer is, who signs in next, and
    /// whether the next session check is refused.
    private final class AccountHost: @unchecked Sendable {
        let users = Locked<[String: UUID]>(["synthetic-account": SubscriptionSignedOutTests.first])
        let nextUser = Locked(SubscriptionSignedOutTests.first)
        let refuseChecks = Locked(false)
        let requests = Locked<[String]>([])
        let issued = Locked(0)

        static func user(_ id: UUID) -> String {
            #"{"id":"\#(id.uuidString.lowercased())","email_address":"owner@example.invalid","email_verified":true}"#
        }

        func answer(_ request: URLRequest) -> StubURLProtocol.Answer {
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? ""
            requests.update { $0.append("\(method) \(path)") }
            let bearer = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
            switch (method, path) {
            case ("GET", "/session"):
                if refuseChecks.value { return .init(status: 401, json: #"{"error":"Sign in to Leverage again."}"#) }
                guard let bearer, let id = users.value[bearer] else {
                    return .init(status: 401, json: #"{"error":"Sign in to Leverage again."}"#)
                }
                return .init(status: 200, json: #"{"user":\#(Self.user(id))}"#)
            case ("POST", "/session"):
                let count = issued.update { value -> Int in
                    value += 1
                    return value
                }
                let token = "signed-in-\(count)"
                let id = nextUser.value
                users.update { $0[token] = id }
                return .init(status: 201, json: #"{"token":"\#(token)","user":\#(Self.user(id))}"#)
            case ("POST", "/workspace_grants"):
                return .init(status: 201, json: #"{"grant":"\#(SubscriptionSignedOutTests.grant)"}"#)
            case ("DELETE", "/session"):
                return .init(status: 204, json: "")
            default:
                return .init(status: 404, json: "{}")
            }
        }
    }

    private let accountHost = AccountHost()
    private var networkChanges: AsyncStream<Bool>.Continuation?

    /// A signed-in app of the first account, whose subscription service
    /// shows `state`, read once and so kept on this Mac.
    private func signedIn(
        _ state: SubscriptionState? = nil, subscriptionService: ((FakeSessionStore) -> any SubscriptionServiceClient)? = nil
    ) async throws -> (AppModel, FakeAppRuntime) {
        scope = UUID()
        accountStore.token.value = "synthetic-account"
        let hostState = accountHost
        let session = StubURLProtocol.session(host: host, scope: scope) { request, _ in hostState.answer(request) }
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { request, _ in
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            let outcome = ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: Date().addingTimeInterval(604_800))
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(outcome))
        }
        let client = HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!)
        let account = HostedAccountAccess(client: client, sessions: accountStore, leases: localStore)
        owner.script {
            $0.systemHealth = { ShellFixtures.health() }
            $0.signOut = { key in .completed(.object([:]), key: key.value, command: .signOut) }
        }
        let runtime = FakeAppRuntime(hostedAccount: account)
        runtime.realSubscriptionService = subscriptionService?(accountStore)
        runtime.fakeSubscriptionService.answer(state ?? .active(plan: .plus, renewsOn: renews))
        let (changes, continuation) = AsyncStream<Bool>.makeStream()
        networkChanges = continuation
        let app = AppModel(runtime: runtime, makeOwnerAPI: { [owner] _, _ in owner },
                           networkChanges: { changes })
        await app.launch()
        try #require(app.phase == .ready)
        let screens = try #require(app.screens)
        #expect(await screens.subscription.refresh())
        #expect(screens.subscription.state == state ?? .active(plan: .plus, renewsOn: renews))
        return (app, runtime)
    }

    private func expectSignedOut(_ app: AppModel, _ runtime: FakeAppRuntime, failure: SignInCopy? = .hostedRejected) async {
        #expect(app.phase == .signIn)
        #expect(app.signIn?.mode == .hosted)
        if let failure { #expect(app.signIn?.failure == failure) }
        #expect(app.screens == nil)
        #expect(accountStore.token.value == nil)
        #expect(await ShellFixtures.eventually { self.localStore.token.value == nil })
        #expect(owner.calls.map(\.operation).last == .signOutOwner)
    }

    private func signIn(_ app: AppModel, as user: UUID) async throws -> ScreenContext {
        accountHost.nextUser.value = user
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        await form.submit()
        try #require(app.phase == .ready)
        return try #require(app.screens)
    }

    // MARK: a hosted session of another account than the workspace's

    @Test("a hosted session of another account than the lease's never opens the workspace, offline either, and is signed out")
    func accountMismatchStaysAtSignIn() async throws {
        let now = Date()
        let lease = HostedWorkspaceLease(accountID: Self.second, localToken: "made-up-other-local", validatedAt: now,
                                         expiresAt: now.addingTimeInterval(604_800), lastSeen: now)
        localStore.token.value = String(decoding: try JSONEncoder().encode(lease), as: UTF8.self)
        // The hosted bearer is the first account's; the lease the second's.
        accountStore.token.value = "synthetic-account"
        scope = UUID()
        let hostState = accountHost
        let session = StubURLProtocol.session(host: host, scope: scope) { request, _ in hostState.answer(request) }
        let account = HostedAccountAccess(
            client: HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!),
            sessions: accountStore, leases: localStore)
        // The local API is healthy and would accept the lease.
        owner.script {
            $0.systemHealth = { ShellFixtures.health() }
            $0.signOut = { key in .completed(.object([:]), key: key.value, command: .signOut) }
        }
        let runtime = FakeAppRuntime(hostedAccount: account)
        let app = AppModel(runtime: runtime, makeOwnerAPI: { [owner] _, _ in owner })
        await app.launch()
        #expect(app.phase == .signIn)
        #expect(app.screens == nil, "no workspace and no subscription screen")
        #expect(app.signIn?.failure == .wrongOwner)
        #expect(accountStore.token.value == nil, "signed out of the other account's session")
        #expect(accountHost.requests.value.contains("DELETE /session"))
        let kept = try JSONDecoder().decode(HostedWorkspaceLease.self, from: Data(try #require(localStore.token.value).utf8))
        #expect(kept.accountID == Self.second && kept.localToken == lease.localToken && kept.pendingRevocation != true,
                "the lease is left to its own account")
        #expect(runtime.fakeSubscriptionService.reads.value == 0)
    }

    @Test("a sign-out whose Keychain writes fail is still recorded, and Sign in shows")
    func unrecordedSignOut() async throws {
        let (app, _) = try await signedIn()
        localStore.failure.value = CocoaError(.fileWriteUnknown)
        defer { localStore.failure.value = nil }
        await app.signOut()
        #expect(app.phase == .signIn)
        #expect(app.screens == nil)
        #expect(app.signIn?.failure == nil, "the record of revocations holds it")
        #expect(accountStore.token.value == nil)
    }

    // MARK: a refusal signs this Mac out and hides, without deleting

    @Test("a refused subscription read returns to Sign in and locks the workspace, as a refused account check does")
    func refusedRead() async throws {
        let (app, runtime) = try await signedIn()
        let subscription = try #require(app.screens?.subscription)
        runtime.fakeSubscriptionService.answer.value = .failure(SubscriptionServiceError.signedOut)
        #expect(await subscription.refresh() == false)
        #expect(subscription.currentPlan == nil)
        await expectSignedOut(app, runtime)
        #expect(runtime.fakeSubscriptionStore.stored.value.state.plan == .plus, "hidden, not deleted")
    }

    @Test("a refused plans read returns to Sign in too")
    func refusedPlansRead() async throws {
        let (app, runtime) = try await signedIn()
        runtime.fakeSubscriptionService.plansAnswer.value = .failure(SubscriptionServiceError.signedOut)
        #expect(await app.screens?.subscription.refreshPlans() == false)
        await expectSignedOut(app, runtime)
    }

    @Test("a refused action on the Subscription page returns to Sign in")
    func refusedAction() async throws {
        let (app, runtime) = try await signedIn()
        let page = try #require(app.screens?.subscriptionPage)
        runtime.fakeSubscriptionService.portalAnswer.value = { _ in throw SubscriptionServiceError.signedOut }
        await page.updatePaymentMethod()
        await expectSignedOut(app, runtime)
    }

    @Test("an unreachable service, a network failure or an unreadable Keychain keeps the session and the kept plan",
          arguments: [
              URLError(.notConnectedToInternet) as any Error, SubscriptionServiceError.unreachable,
              SubscriptionServiceError.invalidResponse, SubscriptionServiceError.sessionUnreadable,
          ])
    func otherFailures(error: any Error) async throws {
        let (app, runtime) = try await signedIn()
        let subscription = try #require(app.screens?.subscription)
        runtime.fakeSubscriptionService.answer.value = .failure(error)
        runtime.fakeSubscriptionService.portalAnswer.value = { _ in throw error }
        #expect(await subscription.refresh() == false)
        await app.screens?.subscriptionPage.updatePaymentMethod()
        #expect(app.phase == .ready)
        #expect(subscription.currentPlan == .plus)
        #expect(accountStore.token.value == "synthetic-account")
        #expect(localStore.token.value != nil)
        #expect(!owner.calls.contains { $0.operation == .signOutOwner })
    }

    @Test("a Keychain that cannot be read while the lease is valid revokes nothing and leaves the helper alone")
    func keychainUnreadable() async throws {
        let subscriptionHost = "keychain.subscription-signed-out.test"
        let (app, runtime) = try await signedIn(subscriptionService: { sessions in
            HostedSubscriptionClient(
                sessions: sessions,
                session: StubURLProtocol.session(host: subscriptionHost, answers: [
                    .init(status: 200, json: #"{"subscription":{"status":"active","plan":"plus","renews_on":"2027-02-15T00:00:00Z"}}"#,
                          headers: ["Content-Type": "application/json"]),
                ]),
                origin: URL(string: "https://\(subscriptionHost)")!)
        })
        let subscription = try #require(app.screens?.subscription)
        #expect(subscription.currentPlan == .plus)
        let lease = localStore.token.value
        let stops = runtime.fakeHelper.stopCount.value
        accountStore.failure.value = CocoaError(.fileReadUnknown)
        defer { accountStore.failure.value = nil }
        #expect(await subscription.refresh() == false)
        #expect(subscription.currentPlan == .plus)
        #expect(app.phase == .ready)
        #expect(localStore.token.value == lease)
        #expect(runtime.fakeHelper.stopCount.value == stops)
        #expect(!owner.calls.contains { $0.operation == .signOutOwner })
        #expect(StubURLProtocol.requests(host: subscriptionHost).count == 1, "the failed read sent nothing")
        #expect(!accountHost.requests.value.contains("DELETE /session"))
    }

    @Test("a refusal whose lease read fails once still signs this Mac's device session out at the local API")
    func leaseReadFailsOnce() async throws {
        let (app, runtime) = try await signedIn()
        let subscription = try #require(app.screens?.subscription)
        runtime.fakeSubscriptionService.answer.value = .failure(SubscriptionServiceError.signedOut)
        localStore.failLoads.value = 1
        #expect(await subscription.refresh() == false)
        #expect(localStore.failLoads.value == 0, "the lease read right after the refusal failed")
        #expect(await ShellFixtures.eventually { self.owner.calls.contains { $0.operation == .signOutOwner } },
                "the device API was told to end the session")
        await expectSignedOut(app, runtime)
    }

    @Test("a cancel queued in a session that ended sends nothing, also when another sign-in has a bearer")
    func queuedCancelAfterNewSignIn() async throws {
        let subscriptionHost = "queued.subscription-signed-out.test"
        let active = #"{"subscription":{"status":"active","plan":"plus","renews_on":"2027-02-15T00:00:00Z"}}"#
        let cancelled = #"{"subscription":{"status":"cancelled","plan":"plus","ends_on":"2027-02-15T00:00:00Z"}}"#
        let (app, _) = try await signedIn(subscriptionService: { sessions in
            HostedSubscriptionClient(
                sessions: sessions,
                session: StubURLProtocol.session(host: subscriptionHost) { request, _ in
                    request.httpMethod == "POST"
                        ? .init(status: 200, json: cancelled, headers: ["Content-Type": "application/json"])
                        : .init(status: 200, json: active, headers: ["Content-Type": "application/json"])
                },
                origin: URL(string: "https://\(subscriptionHost)")!)
        })
        let page = try #require(app.screens?.subscriptionPage)
        page.askToCancel()
        await app.signOut()
        _ = try await signIn(app, as: Self.first)
        #expect(accountStore.token.value != nil, "the new session has a bearer the old page could take")
        await page.confirmCancel()
        #expect(!StubURLProtocol.requests(host: subscriptionHost).contains { $0.method == "POST" })
    }

    @Test("the legacy plan change carries the bearer used to read the subscription's management routes")
    func planChangeUsesManagementSession() async throws {
        let subscriptionHost = "management.subscription-signed-out.test"
        let replaceBearer = Locked(false)
        let bearerOnChange = Locked<String?>(nil)
        let active = #"{"subscription":{"status":"active","plan":"plus","renews_on":"2027-02-15T00:00:00Z"}}"#
        let (app, _) = try await signedIn(subscriptionService: { sessions in
            HostedSubscriptionClient(
                sessions: sessions,
                session: StubURLProtocol.session(host: subscriptionHost) { request, _ in
                    if request.httpMethod == "POST" {
                        bearerOnChange.value = request.value(forHTTPHeaderField: "Authorization")
                    } else if replaceBearer.value {
                        sessions.token.value = "replacement-session"
                    }
                    return .init(status: 200, json: active, headers: ["Content-Type": "application/json"])
                },
                origin: URL(string: "https://\(subscriptionHost)")!)
        })
        let page = try #require(app.screens?.subscriptionPage)
        let bearer = try #require(accountStore.token.value)
        replaceBearer.value = true
        await page.changePlan(to: .pro)
        #expect(accountStore.token.value == "replacement-session")
        #expect(bearerOnChange.value == "Bearer \(bearer)")
    }

    // MARK: whose subscription the next sign-in shows

    enum Ending: String, CaseIterable, Sendable { case signOut, accountRefusal, subscriptionRefusal }

    @Test("after any sign-out the same account sees its kept payment and notes again, and another account sees nothing kept",
          arguments: Ending.allCases)
    func nextSignIn(ending: Ending) async throws {
        let (app, runtime) = try await signedIn(.paymentDue(declined))
        let first = try #require(app.screens?.subscription)
        try first.saveNote(for: declined, previousCount: 0, text: "made-up note")
        #expect(runtime.fakeSubscriptionStore.stored.value.localNotes.map(\.text) == ["made-up note"])

        switch ending {
        case .signOut:
            await app.signOut()
            await expectSignedOut(app, runtime, failure: nil)
        case .accountRefusal:
            accountHost.refuseChecks.value = true
            networkChanges?.yield(false)
            networkChanges?.yield(true)
            try #require(await ShellFixtures.eventually { app.phase == .signIn })
            await expectSignedOut(app, runtime)
            accountHost.refuseChecks.value = false
        case .subscriptionRefusal:
            runtime.fakeSubscriptionService.answer.value = .failure(SubscriptionServiceError.signedOut)
            await first.refresh()
            await expectSignedOut(app, runtime)
        }
        #expect(runtime.fakeSubscriptionStore.stored.value.localNotes.map(\.text) == ["made-up note"], "nothing deleted")

        // The same account returns, its payment still due: its notes are back.
        runtime.fakeSubscriptionService.answer(.paymentDue(declined))
        let again = try await signIn(app, as: Self.first).subscription
        #expect(again.paymentDue == declined, "its own kept state is shown before the read")
        #expect(again.needsYouRow?.localNotes.map(\.text) == ["made-up note"])
        #expect(await again.refresh())
        #expect(again.needsYouRow?.localNotes.map(\.text) == ["made-up note"])

        // Another account signs in: nothing kept for the first is shown.
        await app.signOut()
        runtime.fakeSubscriptionService.answer(.active(plan: .pro, renewsOn: renews))
        let other = try await signIn(app, as: Self.second).subscription
        #expect(other.state == .none)
        #expect(other.needsYouRows.isEmpty)
        #expect(other.snapshot.localNotes.isEmpty)
        #expect(other.rowLine.text == "No subscription")
        #expect(await other.refresh())
        #expect(other.currentPlan == .pro)
        #expect(runtime.fakeSubscriptionStore.others.value[Self.second]?.state.plan == .pro)
        #expect(runtime.fakeSubscriptionStore.stored.value.localNotes.map(\.text) == ["made-up note"])
    }

    // MARK: answers that cross a session

    @Test("a plan change answered after a concurrent refusal is neither shown nor kept, so the next sign-in sees the kept plan")
    func successAfterRefusal() async throws {
        let (app, runtime) = try await signedIn()
        let screens = try #require(app.screens)
        let service = runtime.fakeSubscriptionService
        let (gate, release) = AsyncStream<Void>.makeStream()
        service.gate.value = gate
        let renews = renews
        service.planChangeAnswer.value = { SubscriptionSnapshot(.active(plan: $0, renewsOn: renews)) }
        screens.subscriptionPage.showChangePlan()
        let change = Task { await screens.subscriptionPage.changePlan(to: .pro) }
        try #require(await ShellFixtures.eventually { service.planChanges.value == [.pro] })
        service.answer.value = .failure(SubscriptionServiceError.signedOut)
        await screens.subscription.refresh()
        await expectSignedOut(app, runtime)
        release.finish()
        await change.value
        #expect(runtime.fakeSubscriptionStore.stored.value.state.plan == .plus)
        service.answer.value = .failure(URLError(.notConnectedToInternet))
        let again = try await signIn(app, as: Self.first).subscription
        #expect(again.currentPlan == .plus)
    }

    @Test("a refusal that arrives after a new sign-in leaves the new session and its subscription alone")
    func refusalAfterNewSignIn() async throws {
        let (app, runtime) = try await signedIn()
        let old = try #require(app.screens?.subscription)
        let service = runtime.fakeSubscriptionService
        let (gate, release) = AsyncStream<Void>.makeStream()
        service.readGate.value = gate
        service.answer.value = .failure(SubscriptionServiceError.signedOut)
        let late = Task { await old.refresh() }
        try #require(await ShellFixtures.eventually { service.reads.value == 2 })
        await app.signOut()
        service.readGate.value = nil
        let new = try await signIn(app, as: Self.first).subscription
        let token = accountStore.token.value
        release.finish()
        #expect(await late.value == false)
        #expect(app.phase == .ready)
        #expect(app.screens?.subscription === new)
        #expect(accountStore.token.value == token)
        #expect(new.currentPlan == .plus)
        #expect(runtime.fakeSubscriptionStore.stored.value.state.plan == .plus)
    }
}
