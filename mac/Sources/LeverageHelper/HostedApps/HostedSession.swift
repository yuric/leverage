import Foundation
import LeverageKit

/// The Mac's hosted session as the app that launched the helper gave it,
/// on the helper's standard input (`LocalHelperMessage.hostedSession`,
/// FR-188). It is kept in memory only. The helper never reads the Keychain
/// item and takes nothing about the session from its environment, so a
/// helper someone else started has no session.
final class PipedHostedSession: HostedSessionSource, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?

    init() {}

    func current() -> String? { lock.withLock { token } }

    func set(_ token: String) {
        lock.withLock { self.token = token.isEmpty ? nil : token }
    }
}

extension HostedApps {
    /// The control API the build names (`HostedEndpoints`); nil when no
    /// control host is configured. The client sends the hosted session
    /// `session` gives only to the account service, to mint a short-lived
    /// hosting token; the hosting service sees that token alone (FR-188).
    static func hosting(settings: HelperSettings, session: any HostedSessionSource) -> (any HostingAPI)? {
        guard let url = HostedEndpoints.hostingURL(environment: settings.environment) else { return nil }
        return HostingClient(baseURL: url, session: { session.current() })
    }
}
