import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Sends one batch of optional Mac interaction analytics to Leverage’s MacInteractionKit project.
public struct HostedInteractionClient: Sendable {
    public enum Result: Sendable, Equatable {
        case accepted
        case retry
        case discard
        case invalidBatch
    }

    // Publishable, upload-only routing key. This grants no dashboard or export access.
    private static let projectKey = "mik_fTifNU-_vUYWVYVetTmZ7hXKpQBAxiPY"
    private static let maximumBodyBytes = 128 * 1024

    private let sessions: any SessionStoring
    private let gate: SessionGate
    private let session: URLSession
    let endpoint: URL

    public init(sessions: any SessionStoring, gate: SessionGate) {
        self.init(sessions: sessions, gate: gate, session: HTTPTransport.uncachedSession)
    }

    init(
        sessions: any SessionStoring, gate: SessionGate, session: URLSession,
        origin: URL = URL(string: "https://macinteractionkit.ageoflever.com")!
    ) {
        self.sessions = sessions
        self.gate = gate
        self.session = session
        endpoint = origin.appending(path: "v1/batch")
    }

    /// The caller supplies an encoded batch and decides when to retry.
    public func upload(_ body: Data) async -> Result {
        guard body.count <= Self.maximumBodyBytes,
              gate.isOpen, !Task.isCancelled,
              (try? sessions.load())?.isEmpty == false, !Task.isCancelled else {
            return .discard
        }

        var request = URLRequest(url: endpoint, timeoutInterval: HTTPTransport.requestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Account credentials are only a local eligibility check. Never forward them.
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(Self.projectKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = body

        do {
            let (_, response) = try await GatedSend.data(
                for: request, on: session, delegate: NoAccountRedirects.shared, while: gate)
            guard !Task.isCancelled, gate.isOpen, let http = response as? HTTPURLResponse else {
                return .discard
            }
            switch http.statusCode {
            case 204: return .accepted
            case 400, 413: return .invalidBatch
            case 408, 429, 500...599: return .retry
            default: return .discard
            }
        } catch {
            guard !Task.isCancelled, gate.isOpen, let error = error as? URLError,
                  HTTPTransport.isTransient(error) else { return .discard }
            return .retry
        }
    }
}
