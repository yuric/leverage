import Foundation
import LeverageKit

#if canImport(Security)
import Security
#endif

/// The Mac's hosted session, read from the Keychain item the app keeps it
/// in (service `com.ageoflever.accounts`, the account the app names in
/// `LEVERAGE_HOSTED_SESSION_ACCOUNT`). The app limits that item's access to
/// its own code signature and the helper's (FR-188). No automated test
/// reads the Keychain.
struct KeychainHostedSession: HostedSessionSource {
    static let service = "com.ageoflever.accounts"

    let account: String

    func current() -> String? {
        #if canImport(Security)
        let search: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var found: CFTypeRef?
        guard SecItemCopyMatching(search as CFDictionary, &found) == errSecSuccess, let data = found as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
        #else
        return nil
        #endif
    }
}

extension HostedApps {
    /// The control API the helper's settings name, with the hosted session
    /// `session` gives; nil when no control host is configured.
    static func hosting(settings: HelperSettings, session: any HostedSessionSource) -> (any HostingAPI)? {
        guard let text = settings.environment[EnvironmentKeys.hostingURL], let url = URL(string: text),
              url.scheme == "https" || url.host == "127.0.0.1" || url.host == "localhost" else { return nil }
        return HostingClient(baseURL: url, session: { session.current() })
    }

    /// The hosted session of the helper's settings: the Keychain item the
    /// app named, or none.
    static func session(settings: HelperSettings) -> any HostedSessionSource {
        guard let account = settings.environment[EnvironmentKeys.hostedSessionAccount], !account.isEmpty else {
            return NoHostedSession()
        }
        return KeychainHostedSession(account: account)
    }
}
