import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageApp
@testable import LeverageKit

/// The subscription service refuses the hosted session (its 401): the app
/// treats it as the account service's own refusal, so this Mac returns to
/// Sign in and locks the workspace, and the plan kept on this Mac is never
/// shown again, also not to the next account that signs in. Any other
/// failure keeps today's behaviour: the kept plan, and the session.
@MainActor
@Suite("Subscription signed out", .serialized)
final class SubscriptionSignedOutTests {
    private var scope = UUID()
    private let host = "subscription-signed-out.test"
    private let user = #"{"id":"5b9144b7-3c5f-4425-90e9-11bf3c65521a","email_address":"owner@example.invalid","email_verified":true}"#
    nonisolated private static let grant = "lwg_" + String(repeating: "s", count: 43)
    private let localStore = FakeSessionStore()
    private let accountStore = FakeSessionStore()
    private let owner = FakeOwnerAPI()
    private let renews = SubscriptionModelTests.day("2027-02-15")

    /// A signed-in app whose account service answers the launch check, then
    /// `later` in order, and whose subscription service shows Plus.
    private func signedIn(later: [StubURLProtocol.Answer] = []) async throws -> (AppModel, FakeAppRuntime) {
        scope = UUID()
        accountStore.token.value = "synthetic-account"
        let session = StubURLProtocol.session(host: host, scope: scope, answers: [
            .init(status: 200, json: #"{"user":\#(user)}"#),
            .init(status: 201, json: #"{"grant":"\#(Self.grant)"}"#),
        ] + later)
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
        runtime.fakeSubscriptionService.answer(.active(plan: .plus, renewsOn: renews))
        let app = AppModel(runtime: runtime, makeOwnerAPI: { [owner] _, _ in owner },
                           networkChanges: { AsyncStream { $0.finish() } })
        await app.launch()
        try #require(app.phase == .ready)
        let screens = try #require(app.screens)
        #expect(await screens.subscription.refresh())
        #expect(screens.subscription.currentPlan == .plus)
        #expect(runtime.fakeSubscriptionStore.stored.value.state.plan == .plus)
        return (app, runtime)
    }

    private func expectSignedOut(_ app: AppModel, _ runtime: FakeAppRuntime) async {
        #expect(app.phase == .signIn)
        #expect(app.signIn?.mode == .hosted)
        #expect(app.signIn?.failure == .hostedRejected)
        #expect(app.screens == nil)
        #expect(accountStore.token.value == nil)
        #expect(await ShellFixtures.eventually { self.localStore.token.value == nil })
        #expect(owner.calls.map(\.operation).last == .signOutOwner)
        #expect(runtime.fakeSubscriptionStore.stored.value == SubscriptionSnapshot.none)
    }

    @Test("a refused subscription read returns to Sign in and locks the workspace, as a refused account check does")
    func refusedRead() async throws {
        let (app, runtime) = try await signedIn()
        let subscription = try #require(app.screens?.subscription)
        runtime.fakeSubscriptionService.answer.value = .failure(SubscriptionServiceError.signedOut)
        #expect(await subscription.refresh() == false)
        #expect(subscription.currentPlan == nil)
        await expectSignedOut(app, runtime)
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

    @Test("an unreachable service or a network failure keeps the session and the kept plan", arguments: [
        URLError(.notConnectedToInternet) as any Error, SubscriptionServiceError.unreachable,
        SubscriptionServiceError.invalidResponse,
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

    @Test("the next sign-in shows the new account's subscription, never the plan kept before the refusal")
    func nextSignIn() async throws {
        let (app, runtime) = try await signedIn(later: [
            .init(status: 201, json: #"{"token":"other-account","user":\#(user)}"#),
            .init(status: 201, json: #"{"grant":"\#(Self.grant)"}"#),
        ])
        runtime.fakeSubscriptionService.answer.value = .failure(SubscriptionServiceError.signedOut)
        await app.screens?.subscription.refresh()
        await expectSignedOut(app, runtime)

        runtime.fakeSubscriptionService.answer(.active(plan: .pro, renewsOn: renews))
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        await form.submit()
        #expect(app.phase == .ready)
        #expect(accountStore.token.value == "other-account")
        let subscription = try #require(app.screens?.subscription)
        #expect(subscription.currentPlan == nil, "nothing kept from the earlier account is shown before the read")
        #expect(subscription.rowLine.text == "No subscription")
        #expect(await subscription.refresh())
        #expect(subscription.currentPlan == .pro)
    }
}
