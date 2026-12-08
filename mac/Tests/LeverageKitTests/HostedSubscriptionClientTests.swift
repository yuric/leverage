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
            await #expect(throws: SubscriptionServiceError.signedOut) {
                _ = try await client.checkoutStatus(of: SubscriptionCheckout(
                    url: URL(string: "https://checkout.stripe.com/c/pay/cs_test_plus")!, plan: .plus,
                    expiresAt: Self.utc("2026-12-01T10:00:00Z")))
            }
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

    // MARK: the plan list

    @Test("the plan list is a GET of subscription/plans, decoded with retired plans and unknown fields")
    func plans() async throws {
        let host = "plans.subscription.test"
        let client = client(host, answers: [Self.json(200, SubscriptionTests.planListJSON)])
        let plans = try await client.plans().plans
        #expect(plans.map(\.key) == ["pro", "legacy"])
        #expect(plans.map(\.offered) == [true, false])
        #expect(plans[0].amountCents == 10000)
        let sent = StubURLProtocol.requests(host: host)
        #expect(sent.count == 1)
        #expect(sent[0].method == "GET" && sent[0].url?.path() == "/subscription/plans")
    }

    @Test("the plan list carries the features, No subscription's settings and each plan's (FR-191)")
    func planFeatures() async throws {
        let client = client("plan-features.subscription.test", answers: [Self.json(200, PlanFeaturesTests.listJSON)])
        let list = try await client.plans()
        #expect(list == (try PlanFeaturesTests.list()))
        #expect(list.noSubscription?.features[.agents].limit == 3)
        #expect(list.plans.first?.featureLines.count == 6)
        #expect(client.isAvailable)
    }

    @Test("the plan list needs no session, and its failures are the service's")
    func plansUnsignedAndFailing() async throws {
        let host = "plans-open.subscription.test"
        let open = client(host, answers: [Self.json(200, #"{"plans":[]}"#)], token: nil)
        #expect(try await open.plans() == .empty)
        #expect(StubURLProtocol.requests(host: host)[0].header("Authorization") == nil)

        let failing = client("plans-bad.subscription.test", answers: [
            Self.json(200, #"{"nope":1}"#), Self.json(503, "{}"),
        ])
        await #expect(throws: SubscriptionServiceError.invalidResponse) { _ = try await failing.plans() }
        await #expect(throws: SubscriptionServiceError.unreachable) { _ = try await failing.plans() }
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

    @Test("against an older service, which names no attempt, Cancel cannot be confirmed and sends nothing")
    func cancelWithoutAttempt() async throws {
        let host = "cancel-older-service.subscription.test"
        let client = client(host, answers: [
            Self.json(201, #"{"checkout":{"url":"https://checkout.stripe.com/c/pay/cs_test_plus","plan":"plus","expires_at":"2026-12-01T10:00:00Z"}}"#),
            .init(status: 204, json: ""),
        ])
        let checkout = try await client.openCheckout(for: .plus)
        #expect(checkout.attempt == nil)
        await #expect(throws: SubscriptionServiceError.invalidResponse) { _ = try await client.cancelCheckout(checkout) }
        let sent = StubURLProtocol.requests(host: host)
        #expect(sent.map(\.method) == ["POST"], "the DELETE that ends whichever Checkout is open is never sent")
    }

    @Test("Checkout keeps the attempt id the service answers, and a Checkout from a service that answers none has no id")
    func checkoutAttempt() async throws {
        let host = "checkout-attempt.subscription.test"
        let client = client(host, answers: [
            Self.json(201, #"{"checkout":{"id":"41","url":"https://checkout.stripe.com/c/pay/cs_test_plus","plan":"plus","expires_at":"2026-12-01T10:00:00Z"}}"#),
            Self.json(201, #"{"checkout":{"url":"https://checkout.stripe.com/c/pay/cs_test_plus","plan":"plus","expires_at":"2026-12-01T10:00:00Z"}}"#),
            Self.json(201, #"{"checkout":{"id":"","url":"https://checkout.stripe.com/c/pay/cs_test_plus","plan":"plus"}}"#),
            Self.json(201, #"{"checkout":{"id":"4/1","url":"https://checkout.stripe.com/c/pay/cs_test_plus","plan":"plus"}}"#),
        ])
        #expect(try await client.openCheckout(for: .plus).attempt == "41")
        #expect(try await client.openCheckout(for: .plus).attempt == nil)
        for _ in 0..<2 {
            await #expect(throws: SubscriptionServiceError.invalidResponse) { _ = try await client.openCheckout(for: .plus) }
        }
    }

    @Test("Cancel of an attempt is a DELETE of its own route, answering whether it expired or was paid")
    func cancelNamesAttempt() async throws {
        let host = "cancel-attempt.subscription.test"
        let answer = { (status: String) in
            Self.json(200, #"{"checkout":{"id":"41","plan":"plus","expires_at":"2026-12-01T10:00:00Z","status":"\#(status)"}}"#)
        }
        let client = client(host, answers: [answer("expired"), answer("complete")])
        let page = URL(string: "https://checkout.stripe.com/c/pay/cs_test_plus")!
        let checkout = SubscriptionCheckout(url: page, plan: .plus, expiresAt: Self.utc("2026-12-01T10:00:00Z"), attempt: "41")
        #expect(try await client.cancelCheckout(checkout) == .expired)
        #expect(try await client.cancelCheckout(checkout) == .complete)
        let sent = StubURLProtocol.requests(host: host)
        #expect(sent.map(\.method) == ["DELETE", "DELETE"])
        #expect(sent.allSatisfy { $0.url?.path() == "/subscription/checkout/41" && $0.url?.query() == nil })
        #expect(sent.allSatisfy { $0.header("Authorization") == "Bearer \(Self.bearer)" })
    }

    @Test("against a service without the attempt route, Cancel cannot be confirmed and never falls back to ending whatever is open")
    func cancelAgainstOldRoutes() async throws {
        let host = "cancel-old-routes.subscription.test"
        let client = client(host, answers: [
            .init(status: 404, json: "<html>Not Found</html>", headers: ["Content-Type": "text/html"]),
            Self.json(404, #"{"error":"There is no such Checkout."}"#),
            Self.json(200, #"{"checkout":{"id":"42","plan":"plus","expires_at":null,"status":"expired"}}"#),
            Self.json(200, #"{"checkout":{"id":"41","plan":"plus","expires_at":null,"status":"open"}}"#),
            Self.json(204, ""),
        ])
        let checkout = SubscriptionCheckout(
            url: URL(string: "https://checkout.stripe.com/c/pay/cs_test_plus")!, plan: .plus, attempt: "41")
        for _ in 0..<5 {
            await #expect(throws: SubscriptionServiceError.invalidResponse) { _ = try await client.cancelCheckout(checkout) }
        }
        let sent = StubURLProtocol.requests(host: host)
        #expect(sent.count == 5)
        #expect(sent.allSatisfy { $0.method == "DELETE" && $0.url?.path() == "/subscription/checkout/41" })
    }

    @Test("a status read by attempt takes an attempt with no expiry; a read by plan and expiry does not")
    func checkoutStatusNullExpiry() async throws {
        let host = "checkout-status-null.subscription.test"
        let client = client(host, answers: [
            Self.json(200, #"{"checkout":{"id":"41","plan":"plus","expires_at":null,"status":"expired"}}"#),
            Self.json(200, #"{"checkout":{"id":"41","plan":"plus","status":"open"}}"#),
            Self.json(200, #"{"checkout":{"plan":"plus","expires_at":null,"status":"open"}}"#),
        ])
        let page = URL(string: "https://checkout.stripe.com/c/pay/cs_test_plus")!
        let named = SubscriptionCheckout(url: page, plan: .plus, attempt: "41")
        #expect(try await client.checkoutStatus(of: named) == .expired)
        #expect(try await client.checkoutStatus(of: named) == .open)
        await #expect(throws: SubscriptionServiceError.invalidResponse) {
            _ = try await client.checkoutStatus(of: SubscriptionCheckout(url: page, plan: .plus, expiresAt: Self.utc("2026-12-01T10:00:00Z")))
        }
    }

    @Test("a Checkout with an attempt id is read by that id alone, also with no expiry, and an answer about another attempt is not understood")
    func checkoutStatusByAttempt() async throws {
        let host = "checkout-status-attempt.subscription.test"
        let client = client(host, answers: [
            Self.json(200, #"{"checkout":{"id":"41","plan":"plus","expires_at":"2026-12-01T10:00:00Z","status":"expired"}}"#),
            Self.json(200, #"{"checkout":{"id":"41","plan":"plus","expires_at":"2026-12-01T10:00:00Z","status":"open"}}"#),
            Self.json(200, #"{"checkout":null}"#),
            Self.json(200, #"{"checkout":{"id":"42","plan":"plus","expires_at":"2026-12-01T10:00:00Z","status":"open"}}"#),
            Self.json(200, #"{"checkout":{"plan":"plus","expires_at":"2026-12-01T10:00:00Z","status":"open"}}"#),
            Self.json(200, #"{"checkout":{"id":"41","plan":"pro","expires_at":"2026-12-01T10:00:00Z","status":"open"}}"#),
        ])
        let page = URL(string: "https://checkout.stripe.com/c/pay/cs_test_plus")!
        let checkout = SubscriptionCheckout(url: page, plan: .plus, expiresAt: Self.utc("2026-12-01T10:00:00Z"), attempt: "41")
        #expect(try await client.checkoutStatus(of: checkout) == .expired)
        #expect(try await client.checkoutStatus(of: SubscriptionCheckout(url: page, plan: .plus, attempt: "41")) == .open)
        #expect(try await client.checkoutStatus(of: checkout) == nil)
        for _ in 0..<3 {
            await #expect(throws: SubscriptionServiceError.invalidResponse) { _ = try await client.checkoutStatus(of: checkout) }
        }
        let sent = StubURLProtocol.requests(host: host)
        #expect(sent.count == 6)
        #expect(sent.allSatisfy { $0.method == "GET" && $0.url?.path() == "/subscription/checkout" })
        #expect(sent.allSatisfy { $0.url?.query() == "attempt=41" })
    }

    @Test("a Checkout's status is a GET naming its plan and expiry, and each status the service answers is read")
    func checkoutStatus() async throws {
        let host = "checkout-status.subscription.test"
        let expires = Self.utc("2026-12-01T10:00:00Z")
        let answer = { (status: String) in
            Self.json(200, #"{"checkout":{"plan":"plus","expires_at":"2026-12-01T10:00:00Z","status":"\#(status)"}}"#)
        }
        let client = client(host, answers: [
            answer("open"), answer("complete"), answer("expired"), Self.json(200, #"{"checkout":null}"#),
        ])
        let checkout = SubscriptionCheckout(url: URL(string: "https://checkout.stripe.com/c/pay/cs_test_plus")!, plan: .plus, expiresAt: expires)
        var statuses: [SubscriptionCheckoutStatus?] = []
        for _ in 0..<4 { statuses.append(try await client.checkoutStatus(of: checkout)) }
        #expect(statuses == [.open, .complete, .expired, nil])
        let sent = StubURLProtocol.requests(host: host)
        #expect(sent.count == 4)
        let first = try #require(sent.first)
        #expect(first.method == "GET")
        #expect(first.url?.path() == "/subscription/checkout")
        #expect(first.url?.query() == "plan=plus&expires_at=2026-12-01T10:00:00Z")
        #expect(first.header("Authorization") == "Bearer \(Self.bearer)")
        #expect(first.body == nil)
    }

    @Test("a Checkout status for another attempt, of an unknown kind, with no checkout field, or for a Checkout with no expiry is not understood")
    func checkoutStatusChecked() async throws {
        let host = "checkout-status-checked.subscription.test"
        let client = client(host, answers: [
            Self.json(200, #"{"checkout":{"plan":"pro","expires_at":"2026-12-01T10:00:00Z","status":"open"}}"#),
            Self.json(200, #"{"checkout":{"plan":"plus","expires_at":"2026-12-02T10:00:00Z","status":"open"}}"#),
            Self.json(200, #"{"checkout":{"plan":"plus","expires_at":"2026-12-01T10:00:00Z","status":"paid"}}"#),
            Self.json(200, #"{}"#),
        ])
        let page = URL(string: "https://checkout.stripe.com/c/pay/cs_test_plus")!
        let checkout = SubscriptionCheckout(url: page, plan: .plus, expiresAt: Self.utc("2026-12-01T10:00:00Z"))
        for _ in 0..<4 {
            await #expect(throws: SubscriptionServiceError.invalidResponse) { _ = try await client.checkoutStatus(of: checkout) }
        }
        await #expect(throws: SubscriptionServiceError.invalidResponse) {
            _ = try await client.checkoutStatus(of: SubscriptionCheckout(url: page, plan: .plus))
        }
        #expect(StubURLProtocol.requests(host: host).count == 4, "a Checkout with no expiry cannot be named, so nothing is sent")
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

    @Test("an active subscription's next payment is read with its amount; a payment due its period's end (FR-012)")
    func nextPaymentAndPeriodEnd() async throws {
        let host = "next-payment.subscription.test"
        let client = client(host, answers: [
            Self.json(200, #"{"subscription":{"status":"active","plan":"plus","renews_on":"2027-01-15T10:30:00Z","next_payment":{"amount_cents":2163,"currency":"usd"}}}"#),
            Self.json(200, #"{"subscription":{"status":"active","plan":"plus","renews_on":"2027-01-15T10:30:00Z","next_payment":{"currency":"usd"}}}"#),
            Self.json(200, #"{"subscription":{"status":"payment_due","payment_due":{"plan":"plus","amount_cents":2000,"declined_on":"2026-12-15T08:00:00Z","pay_by":"2026-12-29T08:00:00Z","period_ends_on":"2027-01-15T10:30:00Z"}}}"#),
        ])
        #expect(try await client.subscription() == SubscriptionSnapshot(
            .active(plan: .plus, renewsOn: Self.utc("2027-01-15T10:30:00Z")),
            nextPayment: SubscriptionNextPayment(amountCents: 2163, currency: "usd")))
        let unreadable = try await client.subscription()
        #expect(unreadable.nextPayment == nil, "a next payment that cannot be read is left out")
        #expect(unreadable.state.plan == .plus)
        #expect(try await client.subscription().state == .paymentDue(SubscriptionPaymentDue(
            plan: .plus, amountCents: 2000, declinedOn: Self.utc("2026-12-15T08:00:00Z"),
            payBy: Self.utc("2026-12-29T08:00:00Z"), periodEndsOn: Self.utc("2027-01-15T10:30:00Z"))))
    }

    // MARK: receipts, plan changes and cancelling (FR-012 to FR-015)

    @Test("receipts are read with the bearer, newest first as the service lists them, any plan key kept")
    func receipts() async throws {
        let host = "receipts.subscription.test"
        let client = client(host, answers: [
            Self.json(200, #"{"receipts":[{"id":"in_made_up_2","paid_on":"2026-12-15T08:00:00Z","amount_cents":2163,"currency":"usd","plan":"plus","url":"https://invoice.stripe.com/i/made_up_2","pdf_url":"https://pay.stripe.com/invoice/made_up_2/pdf"},{"id":"in_made_up_1","paid_on":"2026-11-15T08:00:00Z","amount_cents":700,"currency":"usd","plan":"gold","url":"https://invoice.stripe.com/i/made_up_1","pdf_url":null}]}"#),
            Self.json(200, #"{"receipts":[]}"#),
        ])
        let receipts = try await client.receipts()
        #expect(receipts == [
            SubscriptionReceipt(
                id: "in_made_up_2", paidOn: Self.utc("2026-12-15T08:00:00Z"), amountCents: 2163, currency: "usd",
                plan: .plus, url: URL(string: "https://invoice.stripe.com/i/made_up_2")!,
                pdfURL: URL(string: "https://pay.stripe.com/invoice/made_up_2/pdf")!),
            SubscriptionReceipt(
                id: "in_made_up_1", paidOn: Self.utc("2026-11-15T08:00:00Z"), amountCents: 700, currency: "usd",
                plan: SubscriptionPlan(key: "gold"), url: URL(string: "https://invoice.stripe.com/i/made_up_1")!, pdfURL: nil),
        ])
        #expect(try await client.receipts().isEmpty)
        let sent = StubURLProtocol.requests(host: host)
        #expect(sent.count == 2)
        #expect(sent.allSatisfy { $0.method == "GET" && $0.url?.path() == "/subscription/receipts" })
        #expect(sent.allSatisfy { $0.header("Authorization") == "Bearer \(Self.bearer)" })
    }

    @Test("a receipt whose page is not HTTPS is dropped, and the others are kept; a bad PDF link alone is left out")
    func receiptPagesChecked() async throws {
        let host = "receipt-pages.subscription.test"
        let row = { (id: String, url: String, pdf: String) in
            #"{"id":"\#(id)","paid_on":"2026-12-15T08:00:00Z","amount_cents":2000,"currency":"usd","plan":"plus","url":"\#(url)","pdf_url":"\#(pdf)"}"#
        }
        let rows = [
            row("in_http", "http://invoice.stripe.com/i/1", "https://pay.stripe.com/1"),
            row("in_script", "javascript:alert(1)", "https://pay.stripe.com/1"),
            row("in_user", "https://someone@invoice.stripe.com/i/1", "https://pay.stripe.com/1"),
            row("in_kept", "https://invoice.stripe.com/i/kept", "http://pay.stripe.com/kept"),
        ]
        let client = client(host, answers: [
            Self.json(200, #"{"receipts":[\#(rows.joined(separator: ","))]}"#),
            Self.json(200, #"{"receipts":{"id":"in_1"}}"#),
            Self.json(200, #"{"receipts":[{"id":"in_1"}]}"#),
        ])
        let kept = try await client.receipts()
        #expect(kept.map(\.id) == ["in_kept"])
        #expect(kept.first?.pdfURL == nil)
        for _ in 0..<2 {
            await #expect(throws: SubscriptionServiceError.invalidResponse) { _ = try await client.receipts() }
        }
    }

    @Test("checkout distinguishes a settling previous subscription from an active subscription")
    func checkoutSettling() async {
        let host = client("settling.subscription.test", answers: [
            Self.json(409, #"{"code":"subscription_settling","error":"Wait for invoice items."}"#)
        ])
        await #expect(throws: SubscriptionServiceError.checkoutSettling) { _ = try await host.openCheckout(for: .plus) }
    }

    @Test("a switch review sends only the selected plan and commits only the reviewed token")
    func switchReview() async throws {
        let host = "review.subscription.test"
        let client = client(host, answers: [
            Self.json(200, #"{"review":{"action":"switch","plan":"pro","token":"one-time","currency":"usd","amount_cents":3000,"adjustment_cents":1000,"interval":"month","interval_count":1,"effective_at":"2027-01-15T10:30:00Z","period_ends_at":"2027-02-01T10:30:00Z","restarts_renewal":true}}"#),
            Self.json(200, #"{"subscription":{"status":"active","plan":"pro","renews_on":"2027-02-01T10:30:00Z","management":{"condition":"renewing","amount_cents":3000,"currency":"usd","interval":"month","interval_count":1}}}"#),
            Self.json(409, #"{"error":"Review again."}"#)
        ])
        let terms = try await client.review(.switchPlan, plan: .pro)
        #expect(terms.adjustmentCents == 1000 && terms.restartsRenewal)
        let result = try await client.confirm(terms.token)
        #expect(result.management?.amountCents == 3000)
        await #expect(throws: SubscriptionServiceError.reviewUnavailable) { _ = try await client.confirm(terms.token) }
        let requests = StubURLProtocol.requests(host: host)
        #expect(requests.map { $0.url?.path() } == ["/subscription/review", "/subscription/confirm", "/subscription/confirm"])
        #expect(requests.allSatisfy { $0.header("X-Leverage-Billing-Review") == "1" && $0.header("Authorization") == "Bearer \(Self.bearer)" })
        #expect(try JSONDecoder().decode([String: String].self, from: #require(requests[0].body)) == ["operation": "switch", "plan": "pro"])
        #expect(try JSONDecoder().decode([String: String].self, from: #require(requests[1].body)) == ["token": "one-time"])
    }

    @Test("a review reads charged_now true, false and missing")
    func reviewChargedNow() async throws {
        func body(_ extra: String) -> String {
            #"{"review":{"action":"change","plan":"pro","token":"t","currency":"usd","amount_cents":3000,"adjustment_cents":1000,"interval":"month","interval_count":1,"effective_at":"2027-01-15T10:30:00Z","period_ends_at":"2027-02-01T10:30:00Z","restarts_renewal":false\#(extra)}}"#
        }
        let client = client("charged.subscription.test", answers: [
            Self.json(200, body(#","charged_now":true"#)), Self.json(200, body(#","charged_now":false"#)),
            Self.json(200, body("")),
        ])
        #expect(try await client.review(.change, plan: .pro).chargedNow == true)
        #expect(try await client.review(.change, plan: .pro).chargedNow == false)
        #expect(try await client.review(.change, plan: .pro).chargedNow == nil)
    }

    @Test("a 402 from confirm or plan change names an unpaid upgrade, with a valid invoice page or none")
    func upgradeNotPaid() async throws {
        let invoice = URL(string: "https://invoice.stripe.com/i/made_up")!
        let client = client("unpaid.subscription.test", answers: [
            Self.json(402, #"{"error":"Declined.","code":"upgrade_payment_failed","invoice_url":"https://invoice.stripe.com/i/made_up"}"#),
            Self.json(402, #"{"error":"Authenticate.","code":"upgrade_needs_authentication","invoice_url":"https://invoice.stripe.com/i/made_up"}"#),
            Self.json(402, #"{"error":"Declined.","code":"upgrade_payment_failed"}"#),
            Self.json(402, #"{"error":"Declined.","code":"upgrade_payment_failed","invoice_url":null}"#),
            Self.json(402, #"{"error":"Declined.","code":"upgrade_payment_failed","invoice_url":"http://invoice.stripe.com/i/x"}"#),
            Self.json(402, #"{"error":"Declined.","code":"upgrade_payment_failed","invoice_url":"https://u:p@invoice.stripe.com/i/x"}"#),
            Self.json(402, #"{"error":"Pay up.","code":"something_else"}"#),
            Self.json(402, #"{"error":"Pay up."}"#),
            Self.json(402, #"{"error":"Declined.","code":"upgrade_payment_failed","invoice_url":"https://invoice.stripe.com/i/made_up"}"#),
        ])
        await #expect(throws: SubscriptionServiceError.upgradeNotPaid(needsAuthentication: false, invoice: invoice)) {
            _ = try await client.confirm("t")
        }
        await #expect(throws: SubscriptionServiceError.upgradeNotPaid(needsAuthentication: true, invoice: invoice)) {
            _ = try await client.changePlan(to: .pro)
        }
        for _ in 0..<4 {
            await #expect(throws: SubscriptionServiceError.upgradeNotPaid(needsAuthentication: false, invoice: nil)) {
                _ = try await client.confirm("t")
            }
        }
        for _ in 0..<2 {
            await #expect(throws: SubscriptionServiceError.invalidResponse) { _ = try await client.confirm("t") }
        }
        // A 402 on any other endpoint is not mapped as an unpaid upgrade.
        await #expect(throws: SubscriptionServiceError.invalidResponse) { _ = try await client.cancelSubscription() }
    }

    @Test("billing history reads a refund, its next-invoice adjustment and the original method after the plan ends")
    func priorRefund() async throws {
        let client = client("settlement.subscription.test", answers: [Self.json(200,
            #"{"receipts":[],"settlements":[{"id":"rev_1","revoked_on":"2027-01-15T10:30:00Z","amount_cents":1333,"adjustment_cents":-1000,"cash_cents":1333,"balance_cents":0,"currency":"usd","destination":"Original payment method","status":"pending","invoice_id":"in_test"}]}"#)])
        let history = try await client.billingHistory()
        #expect(history.receipts.isEmpty)
        #expect(history.settlements.first?.adjustmentCents == -1000)
        #expect(history.settlements.first?.status == "pending")
    }

    @Test("a plan change posts the plan key and returns the subscription the service answers with (FR-014)")
    func changePlan() async throws {
        let host = "plan.subscription.test"
        let client = client(host, answers: [
            Self.json(200, #"{"subscription":{"status":"active","plan":"pro","renews_on":"2027-01-15T10:30:00Z","next_payment":{"amount_cents":17000,"currency":"usd"}}}"#),
        ])
        let answer = try await client.changePlan(to: .pro)
        #expect(answer.state == .active(plan: .pro, renewsOn: Self.utc("2027-01-15T10:30:00Z")))
        #expect(answer.nextPayment == SubscriptionNextPayment(amountCents: 17000, currency: "usd"))
        let sent = try #require(StubURLProtocol.requests(host: host).first)
        #expect(sent.method == "POST")
        #expect(sent.url?.path() == "/subscription/plan")
        #expect(sent.header("Authorization") == "Bearer \(Self.bearer)")
        #expect(sent.header("Content-Type") == "application/json")
        #expect(try JSONDecoder().decode([String: String].self, from: #require(sent.body)) == ["plan": "pro"])
    }

    @Test("cancelling posts an empty body and returns the subscription, cancelled with its end date (FR-015)")
    func cancelSubscription() async throws {
        let host = "cancel-subscription.subscription.test"
        let client = client(host, answers: [
            Self.json(200, #"{"subscription":{"status":"cancelled","plan":"plus","ends_on":"2027-01-15T10:30:00Z"}}"#),
        ])
        #expect(try await client.cancelSubscription()
            == SubscriptionSnapshot(.cancelled(plan: .plus, endsOn: Self.utc("2027-01-15T10:30:00Z"))))
        let sent = try #require(StubURLProtocol.requests(host: host).first)
        #expect(sent.method == "POST")
        #expect(sent.url?.path() == "/subscription/cancel")
        #expect(sent.header("Authorization") == "Bearer \(Self.bearer)")
        #expect(try JSONDecoder().decode([String: String].self, from: #require(sent.body)) == [:])
    }

    @Test("a 409 to a plan change or cancel means there is nothing to manage; 502 and 503 are told apart")
    func manageRefusals() async throws {
        let host = "manage-refusals.subscription.test"
        let conflict = Self.json(409, #"{"error":"There is no subscription to change."}"#)
        let client = client(host, answers: [
            conflict, conflict,
            Self.json(502, #"{"error":"Stripe could not be reached."}"#),
            Self.json(503, #"{"error":"Billing is not set up."}"#),
            Self.json(502, #"{"error":"Stripe could not be reached."}"#),
            Self.json(503, #"{"error":"Billing is not set up."}"#),
            Self.json(422, #"{"error":"Unknown plan."}"#),
            Self.json(201, #"{"subscription":{"status":"none"}}"#),
        ])
        await #expect(throws: SubscriptionServiceError.nothingToManage) { _ = try await client.changePlan(to: .plus) }
        await #expect(throws: SubscriptionServiceError.nothingToManage) { _ = try await client.cancelSubscription() }
        await #expect(throws: SubscriptionServiceError.stripeFailed) { _ = try await client.receipts() }
        await #expect(throws: SubscriptionServiceError.notSetUp) { _ = try await client.receipts() }
        await #expect(throws: SubscriptionServiceError.stripeFailed) { _ = try await client.cancelSubscription() }
        await #expect(throws: SubscriptionServiceError.notSetUp) { _ = try await client.changePlan(to: .pro) }
        await #expect(throws: SubscriptionServiceError.invalidResponse) { _ = try await client.changePlan(to: .pro) }
        await #expect(throws: SubscriptionServiceError.invalidResponse) { _ = try await client.cancelSubscription() }
    }

    @Test("a hosted session the Keychain cannot read is not a sign-out, and nothing is sent")
    func unreadableSession() async throws {
        let host = "keychain-unreadable.subscription.test"
        let sessions = FakeSessionStore()
        sessions.token.value = Self.bearer
        sessions.failure.value = CocoaError(.fileReadUnknown)
        let client = HostedSubscriptionClient(
            sessions: sessions,
            session: StubURLProtocol.session(host: host, answers: [
                Self.json(200, #"{"plans":[]}"#),
            ]),
            origin: URL(string: "https://\(host)")!)
        await #expect(throws: SubscriptionServiceError.sessionUnreadable) { _ = try await client.subscription() }
        await #expect(throws: SubscriptionServiceError.sessionUnreadable) { _ = try await client.openCheckout(for: .plus) }
        await #expect(throws: SubscriptionServiceError.sessionUnreadable) { _ = try await client.openPortal(nil) }
        await #expect(throws: SubscriptionServiceError.sessionUnreadable) { _ = try await client.changePlan(to: .pro) }
        await #expect(throws: SubscriptionServiceError.sessionUnreadable) { _ = try await client.cancelSubscription() }
        await #expect(throws: SubscriptionServiceError.sessionUnreadable) { _ = try await client.receipts() }
        #expect(StubURLProtocol.requests(host: host).isEmpty)
        // The plan list needs no sign-in: it is read without a bearer.
        _ = try await client.plans()
        #expect(StubURLProtocol.requests(host: host).map { $0.header("Authorization") } == [nil])
    }

    @Test("a bound client sends the bearer it was bound with, never a later sign-in's, and keeps a failed read")
    func boundBearer() async throws {
        let host = "bound.subscription.test"
        let sessions = FakeSessionStore()
        sessions.token.value = "bearer-of-the-first-session"
        let client = HostedSubscriptionClient(
            sessions: sessions,
            session: StubURLProtocol.session(host: host, answers: [Self.json(200, #"{"receipts":[]}"#)]),
            origin: URL(string: "https://\(host)")!)
        let bound = client.bound()
        sessions.token.value = "bearer-of-a-later-session"
        _ = try await bound.receipts()
        #expect(StubURLProtocol.requests(host: host).map { $0.header("Authorization") }
                == ["Bearer bearer-of-the-first-session"])
        sessions.token.value = nil
        let signedOut = client.bound()
        sessions.token.value = "bearer-of-a-later-session"
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await signedOut.cancelSubscription() }
        sessions.failLoads.value = 1
        let unreadable = client.bound()
        await #expect(throws: SubscriptionServiceError.sessionUnreadable) { _ = try await unreadable.receipts() }
        #expect(StubURLProtocol.requests(host: host).count == 1)
    }

    @Test("with no hosted session no receipt, plan change or cancel is sent")
    func manageNeedsBearer() async throws {
        let host = "manage-unsigned.subscription.test"
        let client = client(host, answers: [Self.json(200, #"{"receipts":[]}"#)], token: nil)
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.receipts() }
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.changePlan(to: .pro) }
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.cancelSubscription() }
        #expect(StubURLProtocol.requests(host: host).isEmpty)
    }

    // MARK: refusals

    @Test(
        "each refusal of the service is told apart",
        arguments: [
            // Only the service's own rejection of the session signs out; any
            // other 401, as from a proxy, is not understood, as for the account service.
            (401, true, SubscriptionServiceError.invalidResponse),
            (401, false, .invalidResponse),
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

    @Test("a grant that prevents opening the portal keeps its support message")
    func portalGrantConflict() async throws {
        let host = "portal-grant.subscription.test"
        let client = client(host, answers: [Self.json(409, #"{"error":"Contact support.","code":"portal_unavailable_during_grant"}"#)])
        await #expect(throws: SubscriptionServiceError.portalUnavailableDuringGrant) { _ = try await client.openPortal(.paymentMethodUpdate) }
    }

    @Test("the service's own rejection of the session is a sign-out, on every call")
    func sessionRejected() async throws {
        let host = "rejected.subscription.test"
        let rejection = Self.json(401, #"{"error":"Sign in to Leverage again."}"#)
        let client = client(host, answers: Array(repeating: rejection, count: 12))
        let checkout = SubscriptionCheckout(
            url: URL(string: "https://checkout.stripe.com/c/pay/cs_test_plus")!, plan: .plus, attempt: "41")
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.subscription() }
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.plans() }
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.openCheckout(for: .plus) }
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.cancelCheckout(checkout) }
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.checkoutStatus(of: checkout) }
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.openPortal(nil) }
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.receipts() }
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.changePlan(to: .pro) }
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.cancelSubscription() }
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.review(.resume, plan: nil) }
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.confirm("once") }
        await #expect(throws: SubscriptionServiceError.signedOut) { _ = try await client.billingHistory() }
        #expect(StubURLProtocol.requests(host: host).count == 12)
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
        let client = client(host, answers: [.failure(.notConnectedToInternet), .failure(.notConnectedToInternet)])
        await #expect(throws: SubscriptionServiceError.unreachable) { _ = try await client.subscription() }
        await #expect(throws: SubscriptionServiceError.unreachable) {
            _ = try await client.cancelCheckout(SubscriptionCheckout(
                url: URL(string: "https://checkout.stripe.com/c/pay/cs_test_plus")!, plan: .plus, attempt: "41"))
        }
    }

    @Test("the subscription service is reached at the account host")
    func accountHost() {
        #expect(HostedSessionClient.origin.absoluteString == "https://accounts.ageoflever.com")
    }
}
