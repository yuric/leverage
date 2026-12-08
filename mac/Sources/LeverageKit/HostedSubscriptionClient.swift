import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The subscription service at the account host (FR-021, ADR 0023), reached
/// with the native session bearer the app keeps in its Keychain session
/// store. The bearer is read for each call, so signing out, which clears it,
/// ends every billing call too; `bound()` reads it once, when an action
/// starts, so the action's calls carry that session's bearer and never a
/// later sign-in's. The app binds the client of a signed-in session to that
/// session's gate (`sending(while:)`): a request starts only while the gate
/// is open, so none starts after Sign out, even with a bearer read before
/// it. Only the account host receives it: requests
/// follow no redirect. Stripe's page URLs it answers with, receipts'
/// included, are returned to the caller and never logged.
public struct HostedSubscriptionClient: SubscriptionServiceClient {
    private let sessions: any SessionStoring
    private let session: URLSession
    private let origin: URL
    private let gate: SessionGate?

    /// `sessions` is the hosted session's store, the one `HostedAccountAccess` keeps.
    public init(sessions: any SessionStoring) {
        self.init(sessions: sessions, session: HTTPTransport.uncachedSession, origin: HostedSessionClient.origin)
    }

    init(sessions: any SessionStoring, session: URLSession, origin: URL, gate: SessionGate? = nil) {
        self.sessions = sessions
        self.session = session
        self.origin = origin
        self.gate = gate
    }

    /// This client with the bearer read now, or the read's failure, in place
    /// of the Keychain: every call it makes is of the session it was bound in.
    public func bound() -> any SubscriptionServiceClient {
        HostedSubscriptionClient(
            sessions: BoundSession(Result { try sessions.load() }), session: session, origin: origin, gate: gate)
    }

    public func sending(while gate: SessionGate) -> any SubscriptionServiceClient {
        HostedSubscriptionClient(sessions: sessions, session: session, origin: origin, gate: gate)
    }

    public func subscription() async throws -> SubscriptionSnapshot {
        let data = try await request("GET", path: "subscription", status: 200)
        return try decode(SubscriptionAnswer.self, from: data).subscription
    }

    /// The plan list needs no sign-in; the bearer is sent when there is one
    /// and the service ignores it.
    public func plans() async throws -> SubscriptionPlanList {
        let data = try await request("GET", path: "subscription/plans", status: 200, requiresSession: false)
        return try decode(SubscriptionPlanList.self, from: data)
    }

    public func openCheckout(for plan: SubscriptionPlan) async throws -> SubscriptionCheckout {
        struct Answer: Decodable {
            struct Checkout: Decodable {
                let url: URL
                let plan: SubscriptionPlan
                let expiresAt: Date?
                let id: String?

                enum CodingKeys: String, CodingKey {
                    case url, plan, id
                    case expiresAt = "expires_at"
                }
            }

            let checkout: Checkout
        }
        let body = try JSONEncoder().encode(["plan": plan.key])
        let data = try await request("POST", path: "subscription/checkout", status: 201, body: body, conflict: .alreadySubscribed)
        let checkout = try decode(Answer.self, from: data).checkout
        guard checkout.plan == plan, checkout.id.map(Self.isAttemptID) ?? true else {
            throw SubscriptionServiceError.invalidResponse
        }
        return SubscriptionCheckout(
            url: try Self.page(checkout.url), plan: checkout.plan, expiresAt: checkout.expiresAt, attempt: checkout.id)
    }

    /// Cancel of the attempt the service gave an id: a DELETE of
    /// subscription/checkout/<id>, a route of its own, so a service without
    /// it answers 404 and ends nothing. That 404, and any answer that is not
    /// this attempt expired or paid, cannot confirm the Cancel and throws;
    /// it never falls back to the DELETE that ends whichever session is
    /// open. A Checkout with no id, from a service that gives none, cannot
    /// be cancelled from here: nothing is sent, and the Cancel is not
    /// confirmed.
    public func cancelCheckout(_ checkout: SubscriptionCheckout) async throws -> SubscriptionCheckoutStatus {
        guard let attempt = checkout.attempt else { throw SubscriptionServiceError.invalidResponse }
        let data = try await request("DELETE", path: "subscription/checkout/\(attempt)", status: 200)
        guard let answer = try decode(CheckoutAnswer.self, from: data).checkout, answer.id == attempt,
              answer.plan == checkout.plan, let status = SubscriptionCheckoutStatus(rawValue: answer.status), status != .open
        else { throw SubscriptionServiceError.invalidResponse }
        return status
    }

    /// A GET of subscription/checkout naming the attempt by its id, or, from
    /// a service that gave none, by the plan and expiry it answered Checkout
    /// with. An answer about another Checkout is not understood.
    public func checkoutStatus(of checkout: SubscriptionCheckout) async throws -> SubscriptionCheckoutStatus? {
        let query: [URLQueryItem]
        if let attempt = checkout.attempt {
            query = Self.naming(attempt)
        } else if let expiresAt = checkout.expiresAt {
            query = [
                URLQueryItem(name: "plan", value: checkout.plan.key),
                URLQueryItem(name: "expires_at", value: expiresAt.formatted(.iso8601)),
            ]
        } else {
            throw SubscriptionServiceError.invalidResponse
        }
        let data = try await request("GET", path: "subscription/checkout", status: 200, query: query)
        guard let answer = try decode(CheckoutAnswer.self, from: data).checkout else { return nil }
        let same = checkout.attempt.map { answer.id == $0 } ?? (answer.expiresAt != nil && answer.expiresAt == checkout.expiresAt)
        guard same, answer.plan == checkout.plan, let status = SubscriptionCheckoutStatus(rawValue: answer.status)
        else { throw SubscriptionServiceError.invalidResponse }
        return status
    }

    /// An attempt id goes into a path: letters, digits, `-` and `_` only.
    private static func isAttemptID(_ id: String) -> Bool {
        !id.isEmpty && id.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_"
        }
    }

    /// The query that names a Checkout attempt by its id, or none.
    private static func naming(_ attempt: String?) -> [URLQueryItem] {
        attempt.map { [URLQueryItem(name: "attempt", value: $0)] } ?? []
    }

    /// The service's answer about one Checkout attempt: its status read and
    /// its Cancel. The attempt may have no expiry.
    private struct CheckoutAnswer: Decodable {
        struct Checkout: Decodable {
            let id: String?
            let plan: SubscriptionPlan
            let expiresAt: Date?
            let status: String

            enum CodingKeys: String, CodingKey {
                case id, plan, status
                case expiresAt = "expires_at"
            }
        }

        /// Null when the service cannot name such a Checkout; the field
        /// itself must be there.
        let checkout: Checkout?

        enum CodingKeys: String, CodingKey { case checkout }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard container.contains(.checkout) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.checkout, .init(codingPath: [], debugDescription: "no checkout"))
            }
            checkout = try container.decodeIfPresent(Checkout.self, forKey: .checkout)
        }
    }

    public func openPortal(_ flow: SubscriptionPortalFlow?) async throws -> URL {
        struct Answer: Decodable {
            struct Portal: Decodable { let url: URL }
            let portal: Portal
        }
        let body = try JSONEncoder().encode(flow.map { ["flow": $0.rawValue] } ?? [:])
        let data = try await request("POST", path: "subscription/portal", status: 201, body: body, conflict: .nothingToManage)
        return try Self.page(decode(Answer.self, from: data).portal.url)
    }

    /// Receipts whose Stripe page fails the check of `page(_:)` are left out,
    /// so one bad row never hides the others; a PDF link that fails it is
    /// dropped alone.
    public func receipts() async throws -> [SubscriptionReceipt] { try await billingHistory().receipts }

    public func billingHistory() async throws -> SubscriptionBillingHistory {
        struct Answer: Decodable {
            struct Receipt: Decodable {
                let id: String
                let paidOn: Date
                let amountCents: Int
                let currency: String
                let plan: String?
                let url: String
                let pdfURL: String?

                enum CodingKeys: String, CodingKey {
                    case id, currency, plan, url
                    case paidOn = "paid_on"
                    case amountCents = "amount_cents"
                    case pdfURL = "pdf_url"
                }
            }

            let receipts: [Receipt]
            let settlements: [SubscriptionSettlement]?
        }
        let data = try await request("GET", path: "subscription/receipts", status: 200)
        let answer = try decode(Answer.self, from: data)
        let receipts = answer.receipts.compactMap { row -> SubscriptionReceipt? in
            guard let url = URL(string: row.url).flatMap({ try? Self.page($0) }) else { return nil }
            return SubscriptionReceipt(
                id: row.id, paidOn: row.paidOn, amountCents: row.amountCents, currency: row.currency,
                plan: row.plan.flatMap(SubscriptionPlan.init(key:)), url: url,
                pdfURL: row.pdfURL.flatMap(URL.init(string:)).flatMap { try? Self.page($0) })
        }
        return SubscriptionBillingHistory(receipts: receipts, settlements: answer.settlements ?? [])
    }

    public func review(_ operation: SubscriptionChangeOperation, plan: SubscriptionPlan?) async throws -> SubscriptionChangeReview {
        struct Answer: Decodable { let review: SubscriptionChangeReview }
        var params = ["operation": operation.rawValue]
        params["plan"] = plan?.key
        let data = try await request("POST", path: "subscription/review", status: 200,
            body: JSONEncoder().encode(params), conflict: .reviewUnavailable)
        let review = try decode(Answer.self, from: data).review
        guard review.action == operation, plan == nil || review.plan == plan,
              review.restartsRenewal == (operation == .resume || operation == .switchPlan), !review.token.isEmpty else {
            throw SubscriptionServiceError.invalidResponse
        }
        return review
    }

    public func confirm(_ token: String) async throws -> SubscriptionSnapshot {
        let data = try await request("POST", path: "subscription/confirm", status: 200,
            body: JSONEncoder().encode(["token": token]), conflict: .reviewUnavailable)
        return try decode(SubscriptionAnswer.self, from: data).subscription
    }

    public func changePlan(to plan: SubscriptionPlan) async throws -> SubscriptionSnapshot {
        let body = try JSONEncoder().encode(["plan": plan.key])
        let data = try await request("POST", path: "subscription/plan", status: 200, body: body, conflict: .nothingToManage)
        return try decode(SubscriptionAnswer.self, from: data).subscription
    }

    public func cancelSubscription() async throws -> SubscriptionSnapshot {
        let body = try JSONEncoder().encode([String: String]())
        let data = try await request("POST", path: "subscription/cancel", status: 200, body: body, conflict: .nothingToManage)
        return try decode(SubscriptionAnswer.self, from: data).subscription
    }

    private struct SubscriptionAnswer: Decodable { let subscription: SubscriptionSnapshot }

    /// Only an HTTPS page with a host is opened in the browser.
    private static func page(_ url: URL) throws -> URL {
        guard url.scheme?.lowercased() == "https", let host = url.host(), !host.isEmpty, url.user == nil,
              url.password == nil
        else { throw SubscriptionServiceError.invalidResponse }
        return url
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder.subscription.decode(type, from: data)
        } catch {
            throw SubscriptionServiceError.invalidResponse
        }
    }

    private func request(
        _ method: String, path: String, status: Int, body: Data? = nil,
        conflict: SubscriptionServiceError = .invalidResponse, requiresSession: Bool = true, query: [URLQueryItem] = []
    ) async throws -> Data {
        // A Keychain that cannot be read is not a sign-out: it is told apart
        // from no session stored, and from the service's refusal, and
        // nothing is sent. The plan list, which needs no session, is read
        // without one.
        let stored: String?
        do {
            stored = try sessions.load().flatMap { $0.isEmpty ? nil : $0 }
        } catch {
            if requiresSession { throw SubscriptionServiceError.sessionUnreadable }
            stored = nil
        }
        if requiresSession, stored == nil { throw SubscriptionServiceError.signedOut }
        var url = origin.appending(path: path)
        if !query.isEmpty { url.append(queryItems: query) }
        var request = URLRequest(url: url, timeoutInterval: HTTPTransport.requestTimeout)
        request.httpMethod = method
        request.setValue("1", forHTTPHeaderField: "X-Leverage-Billing-Review")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let stored { request.setValue("Bearer \(stored)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await GatedSend.data(
                for: request, on: session, delegate: NoAccountRedirects.shared, while: gate)
        } catch is GatedSend.Refused {
            // The session it was sent for is over: as if cancelled.
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is URLError {
            try Task.checkCancellation()
            throw SubscriptionServiceError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw SubscriptionServiceError.invalidResponse }
        // The service's own refusals are JSON with an `error`; a proxy in
        // front of it answers 502 and 503 too, in HTML.
        let problem = http.mimeType == "application/json" ? try? JSONDecoder().decode(Problem.self, from: data) : nil
        let fromService = problem != nil
        switch http.statusCode {
        case status: return data
        // Only the service's own refusal of the session signs out, as with
        // the account service (`HostedSessionClient`): a 401 a proxy answers
        // is not understood, and ends nothing.
        case 401 where problem?.error == Self.sessionRejected:
            throw SubscriptionServiceError.signedOut
        case 409 where conflict == .alreadySubscribed && problem?.code == "subscription_settling":
            throw SubscriptionServiceError.checkoutSettling
        case 409 where path == "subscription/portal" && problem?.code == "portal_unavailable_during_grant":
            throw SubscriptionServiceError.portalUnavailableDuringGrant
        case 409 where fromService: throw conflict
        case 402 where (path == "subscription/confirm" || path == "subscription/plan")
            && (problem?.code == "upgrade_payment_failed" || problem?.code == "upgrade_needs_authentication"):
            // An invoice address that is not an https page is dropped, not
            // an answer the app refuses.
            let invoice = problem?.invoiceURL.flatMap(URL.init(string:)).flatMap { try? Self.page($0) }
            throw SubscriptionServiceError.upgradeNotPaid(
                needsAuthentication: problem?.code == "upgrade_needs_authentication", invoice: invoice)
        case 502 where fromService: throw SubscriptionServiceError.stripeFailed
        case 503 where fromService: throw SubscriptionServiceError.notSetUp
        case 429, 500...599: throw SubscriptionServiceError.unreachable
        default: throw SubscriptionServiceError.invalidResponse
        }
    }

    /// The account service's refusal of the hosted session.
    static let sessionRejected = "Sign in to Leverage again."

    private struct Problem: Decodable {
        let error: String
        let code: String?
        let invoiceURL: String?
        enum CodingKeys: String, CodingKey {
            case error, code
            case invoiceURL = "invoice_url"
        }
    }
}

/// One read of a session store, kept: what `load` gave, or what it threw.
/// It is never written.
private final class BoundSession: SessionStoring, @unchecked Sendable {
    private let read: Result<String?, any Error>

    init(_ read: Result<String?, any Error>) { self.read = read }

    func load() throws -> String? { try read.get() }
    func save(_ token: String) throws { throw CocoaError(.fileWriteNoPermission) }
    func clear() throws { throw CocoaError(.fileWriteNoPermission) }
}
