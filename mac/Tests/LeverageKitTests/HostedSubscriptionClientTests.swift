import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit

/// The subscription service's client (FR-021, ADR 0023) against the
/// answers the service gives in its own tests
/// (`accounts/test/integration/subscriptions_test.rb`): each request's
/// method, path, bearer and body, each answer's decoding, and each refusal.
/// Every test talks to a host of its own.
@Suite("Hosted subscription client")
struct HostedSubscriptionClientTests {
    static let bearer = "made-up-native-session"

    /// A client whose requests to `host` get `answers` in order.
    func client(
        _ host: String, answers: [StubURLProtocol.Answer], token: String? = bearer
    ) -> HostedSubscriptionClient {
        let sessions = FakeSessionStore()
        sessions.token.value = token
        return HostedSubscriptionClient(
            sessions: sessions, session: StubURLProtocol.session(host: host, answers: answers),
            origin: URL(string: "https://\(host)")!)
    }

    static func json(_ status: Int, _ body: String) -> StubURLProtocol.Answer {
        .init(status: status, json: body, headers: ["Content-Type": "application/json; charset=utf-8"])
    }

    static func utc(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }

    // MARK: reading the subscription

    @Test("the state read sends the bearer and decodes each state the service answers, with the payment method")
    func readsEveryState() async throws {
        let host = "read.subscription.test"
        let card = #""payment_method":{"kind":"card","brand":"visa","last4":"4242","exp_month":12,"exp_year":2030}"#
        let client = client(host, answers: [
            Self.json(200, #"{"subscription":{"status":"none"}}"#),
            Self.json(200, #"{"subscription":{"status":"active","plan":"plus","renews_on":"2027-01-15T10:30:00Z",\#(card)}}"#),
            Self.json(200, #"{"subscription":{"status":"cancelled","plan":"plus","ends_on":"2027-01-15T10:30:00Z",\#(card)}}"#),
            Self.json(200, #"{"subscription":{"status":"payment_due","payment_due":{"plan":"plus","amount_cents":2000,"declined_on":"2026-12-15T08:00:00Z","pay_by":"2026-12-29T08:00:00Z"},"payment_method":{"kind":"apple_pay","brand":"visa","last4":"4242","exp_month":12,"exp_year":2030}}}"#),
            Self.json(200, #"{"subscription":{"status":"active","plan":"pro","renews_on":"2027-01-15T10:30:00Z","payment_method":{"kind":"link"}}}"#),
        ])
        let visa = SubscriptionPaymentMethod(kind: .card, brand: "visa", last4: "4242", expMonth: 12, expYear: 2030)
        #expect(try await client.subscription() == .none)
        #expect(try await client.subscription()
            == SubscriptionSnapshot(.active(plan: .plus, renewsOn: Self.utc("2027-01-15T10:30:00Z")), paymentMethod: visa))
        #expect(try await client.subscription()
            == SubscriptionSnapshot(.cancelled(plan: .plus, endsOn: Self.utc("2027-01-15T10:30:00Z")), paymentMethod: visa))
        #expect(try await client.subscription() == SubscriptionSnapshot(
            .paymentDue(SubscriptionPaymentDue(
                plan: .plus, amountCents: 2000, declinedOn: Self.utc("2026-12-15T08:00:00Z"),
                payBy: Self.utc("2026-12-29T08:00:00Z"))),
            paymentMethod: SubscriptionPaymentMethod(
                kind: .applePay, brand: "visa", last4: "4242", expMonth: 12, expYear: 2030)))
        #expect(try await client.subscription().paymentMethod == SubscriptionPaymentMethod(kind: .link))

        let sent = StubURLProtocol.requests(host: host)
        #expect(sent.count == 5)
        #expect(sent.allSatisfy { $0.method == "GET" && $0.url?.path() == "/subscription" })
        #expect(sent.allSatisfy { $0.header("Authorization") == "Bearer \(Self.bearer)" })
        #expect(sent.allSatisfy { $0.header("Accept") == "application/json" })
    }

    @Test("with no hosted session on this Mac nothing is sent")
    func noBearer() async throws {
        let host = "unsigned.subscription.test"
        for token in [nil, ""] {
            let client = client(host, answers: [Self.json(200, #"{"subscription":{"status":"none"}}"#)], token: token)
            await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.subscription() }
            await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.openCheckout(for: .plus) }
        }
        #expect(StubURLProtocol.requests(host: host).isEmpty)
    }

    @Test("an answer that is not the service's shape is not understood")
    func malformedState() async throws {
        let host = "malformed.subscription.test"
        let client = client(host, answers: [
            Self.json(200, #"{"subscription":{"status":"gold"}}"#),
            Self.json(200, #"{"status":"none"}"#),
            Self.json(200, "<html></html>"),
        ])
        for _ in 0..<3 {
            await #expect(throws: SubscriptionServiceError.invalidResponse) { _ = try await client.subscription() }
        }
    }

    // MARK: Checkout

    @Test("Checkout posts the plan key and returns Stripe's page for that plan")
    func checkout() async throws {
        let host = "checkout.subscription.test"
        let client = client(host, answers: [
            Self.json(201, #"{"checkout":{"url":"https://checkout.stripe.com/c/pay/cs_test_plus","plan":"plus","expires_at":"2026-12-01T10:00:00Z"}}"#),
        ])
        let checkout = try await client.openCheckout(for: .plus)
        #expect(checkout == SubscriptionCheckout(
            url: URL(string: "https://checkout.stripe.com/c/pay/cs_test_plus")!, plan: .plus,
            expiresAt: Self.utc("2026-12-01T10:00:00Z")))
        let sent = try #require(StubURLProtocol.requests(host: host).first)
        #expect(sent.method == "POST")
        #expect(sent.url?.path() == "/subscription/checkout")
        #expect(sent.header("Authorization") == "Bearer \(Self.bearer)")
        #expect(sent.header("Content-Type") == "application/json")
        let body = try JSONDecoder().decode([String: String].self, from: #require(sent.body))
        #expect(body == ["plan": "plus"])
    }

    @Test("a Checkout page that is not HTTPS, or for another plan, is never opened")
    func checkoutPageChecked() async throws {
        let host = "checkout-page.subscription.test"
        let client = client(host, answers: [
            Self.json(201, #"{"checkout":{"url":"http://checkout.stripe.com/c/pay/cs_test_1","plan":"plus","expires_at":null}}"#),
            Self.json(201, #"{"checkout":{"url":"javascript:alert(1)","plan":"plus"}}"#),
            Self.json(201, #"{"checkout":{"url":"https://checkout.stripe.com/c/pay/cs_test_1","plan":"pro"}}"#),
        ])
        for _ in 0..<3 {
            await #expect(throws: SubscriptionServiceError.invalidResponse) { _ = try await client.openCheckout(for: .plus) }
        }
    }

    @Test("cancelling Checkout sends DELETE and takes the empty answer")
    func cancelCheckout() async throws {
        let host = "cancel.subscription.test"
        let client = client(host, answers: [.init(status: 204, json: "")])
        try await client.cancelCheckout()
        let sent = try #require(StubURLProtocol.requests(host: host).first)
        #expect(sent.method == "DELETE")
        #expect(sent.url?.path() == "/subscription/checkout")
        #expect(sent.header("Authorization") == "Bearer \(Self.bearer)")
    }

    // MARK: the customer portal

    @Test("the portal posts the flow, or none for the front page, and returns Stripe's page")
    func portal() async throws {
        let host = "portal.subscription.test"
        let client = client(host, answers: [
            Self.json(201, #"{"portal":{"url":"https://billing.stripe.com/p/session/test_1"}}"#),
        ])
        let flows: [SubscriptionPortalFlow?] = [nil] + SubscriptionPortalFlow.allCases
        for flow in flows {
            #expect(try await client.openPortal(flow) == URL(string: "https://billing.stripe.com/p/session/test_1")!)
        }
        let sent = StubURLProtocol.requests(host: host)
        #expect(sent.allSatisfy { $0.method == "POST" && $0.url?.path() == "/subscription/portal" })
        let bodies = try sent.map { try JSONDecoder().decode([String: String].self, from: #require($0.body)) }
        #expect(bodies == [
            [:], ["flow": "payment_method_update"], ["flow": "subscription_update"], ["flow": "subscription_cancel"],
        ])
    }

    // MARK: refusals

    @Test(
        "each refusal of the service is told apart",
        arguments: [
            (401, true, SubscriptionServiceError.signedOut),
            (401, false, .signedOut),
            (409, true, .alreadySubscribed),
            (502, true, .stripeFailed),
            (503, true, .notSetUp),
            (502, false, .unreachable),
            (503, false, .unreachable),
            (500, true, .unreachable),
            (429, false, .unreachable),
            (422, true, .invalidResponse),
            (404, false, .invalidResponse),
        ])
    func refusals(status: Int, fromService: Bool, expected: SubscriptionServiceError) async throws {
        let host = "refusal-\(status)-\(fromService).subscription.test"
        let answer: StubURLProtocol.Answer = fromService
            ? Self.json(status, #"{"error":"A made-up refusal."}"#)
            : .init(status: status, json: "<html>Bad gateway</html>", headers: ["Content-Type": "text/html"])
        let client = client(host, answers: [answer])
        await #expect(throws: expected) { _ = try await client.openCheckout(for: .starter) }
    }

    @Test("a 409 from the portal means there is nothing to manage")
    func portalConflict() async throws {
        let host = "portal-conflict.subscription.test"
        let client = client(host, answers: [Self.json(409, #"{"error":"There is no subscription to manage."}"#)])
        await #expect(throws: SubscriptionServiceError.nothingToManage) { _ = try await client.openPortal(nil) }
        await #expect(throws: SubscriptionServiceError.nothingToManage) {
            _ = try await client.openPortal(.subscriptionCancel)
        }
    }

    @Test("a network failure is an unreachable service")
    func network() async throws {
        let host = "offline.subscription.test"
        let client = client(host, answers: [.failure(.notConnectedToInternet)])
        await #expect(throws: SubscriptionServiceError.unreachable) { _ = try await client.subscription() }
        await #expect(throws: SubscriptionServiceError.unreachable) { try await client.cancelCheckout() }
    }

    @Test("the subscription service is reached at the account host")
    func accountHost() {
        #expect(HostedSessionClient.origin.absoluteString == "https://accounts.ageoflever.com")
    }
}
