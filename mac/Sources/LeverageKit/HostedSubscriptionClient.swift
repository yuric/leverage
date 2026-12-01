import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The subscription service at the account host (FR-021, ADR 0023), reached
/// with the native session bearer the app keeps in its Keychain session
/// store. The bearer is read for each call, so signing out, which clears it,
/// ends every billing call too. Only the account host receives it: requests
/// follow no redirect. Stripe's page URLs it answers with are returned to
/// the caller and never logged.
public struct HostedSubscriptionClient: SubscriptionServiceClient {
    private let sessions: any SessionStoring
    private let session: URLSession
    private let origin: URL

    /// `sessions` is the hosted session's store, the one `HostedAccountAccess` keeps.
    public init(sessions: any SessionStoring) {
        self.init(sessions: sessions, session: HTTPTransport.uncachedSession, origin: HostedSessionClient.origin)
    }

    init(sessions: any SessionStoring, session: URLSession, origin: URL) {
        self.sessions = sessions
        self.session = session
        self.origin = origin
    }

    public func subscription() async throws -> SubscriptionSnapshot {
        struct Answer: Decodable { let subscription: SubscriptionSnapshot }
        let data = try await request("GET", path: "subscription", status: 200)
        return try decode(Answer.self, from: data).subscription
    }

    public func openCheckout(for plan: SubscriptionPlan) async throws -> SubscriptionCheckout {
        struct Answer: Decodable {
            struct Checkout: Decodable {
                let url: URL
                let plan: SubscriptionPlan
                let expiresAt: Date?

                enum CodingKeys: String, CodingKey {
                    case url, plan
                    case expiresAt = "expires_at"
                }
            }

            let checkout: Checkout
        }
        let body = try JSONEncoder().encode(["plan": plan.rawValue])
        let data = try await request("POST", path: "subscription/checkout", status: 201, body: body, conflict: .alreadySubscribed)
        let checkout = try decode(Answer.self, from: data).checkout
        guard checkout.plan == plan else { throw SubscriptionServiceError.invalidResponse }
        return SubscriptionCheckout(url: try Self.page(checkout.url), plan: checkout.plan, expiresAt: checkout.expiresAt)
    }

    public func cancelCheckout() async throws {
        _ = try await request("DELETE", path: "subscription/checkout", status: 204)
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
        conflict: SubscriptionServiceError = .invalidResponse
    ) async throws -> Data {
        guard let token = try? sessions.load(), !token.isEmpty else { throw SubscriptionServiceError.signedOut }
        var request = URLRequest(url: origin.appending(path: path), timeoutInterval: HTTPTransport.requestTimeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: NoAccountRedirects.shared)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is URLError {
            try Task.checkCancellation()
            throw SubscriptionServiceError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw SubscriptionServiceError.invalidResponse }
        // The service's own refusals are JSON with an `error`; a proxy in
        // front of it answers 502 and 503 too, in HTML.
        let fromService = http.mimeType == "application/json" && Self.hasError(data)
        switch http.statusCode {
        case status: return data
        case 401: throw SubscriptionServiceError.signedOut
        case 409 where fromService: throw conflict
        case 502 where fromService: throw SubscriptionServiceError.stripeFailed
        case 503 where fromService: throw SubscriptionServiceError.notSetUp
        case 429, 500...599: throw SubscriptionServiceError.unreachable
        default: throw SubscriptionServiceError.invalidResponse
        }
    }

    private static func hasError(_ data: Data) -> Bool {
        struct Problem: Decodable { let error: String }
        return (try? JSONDecoder().decode(Problem.self, from: data)) != nil
    }
}
