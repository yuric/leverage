import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Sends one batch of optional Mac interaction analytics to the accounts service.
public struct HostedInteractionClient: Sendable {
    public enum Result: Sendable, Equatable {
        case accepted
        case retry
        case discard
    }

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
        origin: URL = HostedSessionClient.origin
    ) {
        self.sessions = sessions
        self.gate = gate
        self.session = session
        endpoint = origin.appending(path: "mac/interactions")
    }

    /// The caller supplies an encoded batch and decides when to retry.
    public func upload(_ body: Data) async -> Result {
        guard body.count <= Self.maximumBodyBytes,
              gate.isOpen, !Task.isCancelled,
              let token = try? sessions.load(), !token.isEmpty, !Task.isCancelled else {
            return .discard
        }

        var request = URLRequest(url: endpoint, timeoutInterval: HTTPTransport.requestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = body

        do {
            let (_, response) = try await GatedSend.data(
                for: request, on: session, delegate: NoAccountRedirects.shared, while: gate)
            guard !Task.isCancelled, gate.isOpen, let http = response as? HTTPURLResponse else {
                return .discard
            }
            switch http.statusCode {
            case 204: return .accepted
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
