import Foundation
import LeverageKit

/// Where the owner's session token is kept between launches (plan MA-7).
public enum SessionStores {
    /// `LEVERAGE_SESSION_STORE=memory` keeps the session out of the Keychain
    /// (the smoke run); otherwise it is kept in the owner's login Keychain,
    /// under an account of its own for a support folder other than the
    /// standard one, whose server is another workspace.
    public static func make(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> any SessionStoring {
        if environment[EnvironmentKeys.sessionStore] == "memory" { return MemorySessionStore() }
        guard let suffix = SupportFolder(environment: environment, home: home).isolationSuffix else {
            return KeychainSessionStore()
        }
        return KeychainSessionStore(account: "owner-session-\(suffix)")
    }
}

extension SessionStores {
    /// Where this Mac's device token is kept (it outlasts a sign-out): memory
    /// when `LEVERAGE_SESSION_STORE=memory`, else an app-only Keychain item.
    public static func makeDeviceToken(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> any SessionStoring {
        if environment[EnvironmentKeys.sessionStore] == "memory" { return MemorySessionStore() }
        let suffix = SupportFolder(environment: environment, home: home).isolationSuffix.map { "-\($0)" } ?? ""
        return KeychainSessionStore(account: "owner-device-token\(suffix)", appOnly: true)
    }
}

/// The session in memory only: it ends with the app. For the smoke run;
/// tests use LeverageTestSupport's `FakeSessionStore` or this.
public final class MemorySessionStore: SessionStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?

    public init() {}

    public func load() throws -> String? { lock.withLock { token } }
    public func save(_ token: String) throws { lock.withLock { self.token = token } }
    public func clear() throws { lock.withLock { token = nil } }
}

public enum SessionStoreError: Error, Equatable, Sendable {
    /// A Keychain call failed with this status.
    case keychain(status: Int32)
}
