import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum HostedSessionError: Error, Equatable, Sendable {
    case rejected, grantRejected, onlineRequired, wrongOwner, rateLimited, unavailable, invalidResponse
    case invalidRegistration
    case localPasswordRequired, deviceSessionExpired
    case localPasswordRateLimited(retryAfter: Int?)
    /// Account deletion refused the password entered for it.
    case passwordRejected
    /// Account deletion refused while Stripe still bills the account's
    /// subscription: the owner cancels it first. `message` is the account
    /// service's own refusal, which says how to reach Stripe's billing
    /// portal (FR-086), or nil when the reply has none.
    case subscriptionRunning(message: String?)
    /// Account deletion refused because Stripe could not be read or an open
    /// checkout could not be expired; nothing changed and the owner can try
    /// again. The app shows its own line: the service's text may speak of
    /// its billing setup, which product copy never names.
    case billingUnavailable
    /// Account deletion refused because the account is the last verified,
    /// unlocked admin (FR-100): another account must be made admin first.
    case lastAdmin
}

/// The account service assigns the stable ID. Emails may change.
public struct HostedUser: Decodable, Sendable {
    public let id: UUID
    private let emailAddress: String
    fileprivate let emailVerified: Bool

    enum CodingKeys: String, CodingKey {
        case id, emailAddress = "email_address", emailVerified = "email_verified"
    }
}

public struct HostedLogin: Decodable, Sendable, HidesToken {
    public let token: String
    public let user: HostedUser
    /// The device token the service returns with every sign-in. It is saved
    /// for the next sign-in, never shown, and absent when the reply has none.
    /// Anything but a non-empty string of at most 1024 bytes reads as absent.
    public let deviceToken: String?
    public var fieldsWithoutToken: [(String, String)] { [] }

    enum CodingKeys: String, CodingKey { case token, user, deviceToken = "device_token" }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        token = try values.decode(String.self, forKey: .token)
        user = try values.decode(HostedUser.self, forKey: .user)
        let sent = try? values.decodeIfPresent(String.self, forKey: .deviceToken)
        deviceToken = sent.flatMap { !$0.isEmpty && $0.utf8.count <= 1024 ? $0 : nil }
    }
}

public struct HostedSessionClient: Sendable {
    /// The account host: sign-in and the subscription service (ADR 0023).
    static let origin = URL(string: "https://accounts.ageoflever.com")!
    public static var signupURL: URL { origin.appending(path: "signup") }
    public static var recoveryURL: URL { origin.appending(path: "forgot-password") }
    public static let privacyURL = URL(string: "https://ageoflever.com/privacy.html")!
    public static let termsURL = URL(string: "https://ageoflever.com/terms.html")!

    private let session: URLSession
    private let accountEndpoint: URL
    public init() {
        session = HTTPTransport.uncachedSession
        accountEndpoint = Self.origin.appending(path: "session")
    }

    init(session: URLSession, accountEndpoint: URL = Self.origin.appending(path: "session")) {
        self.session = session
        self.accountEndpoint = accountEndpoint
    }

    /// Queues verification mail when appropriate. Registration never issues a session.
    public func register(_ credentials: SignInRequest) async throws {
        let body = try JSONEncoder().encode(["registration": credentials])
        _ = try await request("POST", status: 202, url: registrationEndpoint, body: body)
    }

    public func resendVerification(emailAddress: String) async throws {
        let body = try JSONEncoder().encode(["verification": ["email_address": emailAddress]])
        let endpoint = accountEndpoint.deletingLastPathComponent().appending(path: "verification/resend")
        _ = try await request("POST", status: 202, url: endpoint, body: body)
    }

    private var registrationEndpoint: URL {
        accountEndpoint.deletingLastPathComponent().appending(path: "registration")
    }

    /// `deviceToken` is the one the last sign-in on this Mac returned: it
    /// exempts this Mac from the per-account limit on wrong passwords.
    /// It is left out of the body when the Mac holds none.
    public func signIn(_ credentials: SignInRequest, deviceToken: String? = nil) async throws -> HostedLogin {
        struct Body: Encodable {
            let session: Session
            struct Session: Encodable {
                let emailAddress: String
                let password: String
                let deviceToken: String?
                enum CodingKeys: String, CodingKey {
                    case emailAddress = "email_address", password, deviceToken = "device_token"
                }
            }
        }
        let body = Body(session: .init(emailAddress: credentials.emailAddress, password: credentials.password,
                                       deviceToken: deviceToken))
        let data = try await request("POST", status: 201, body: JSONEncoder().encode(body))
        let login = try JSONDecoder().decode(HostedLogin.self, from: data)
        guard login.user.emailVerified, !login.token.isEmpty else { throw HostedSessionError.rejected }
        return login
    }

    public func validate(_ token: String) async throws -> HostedUser {
        struct Response: Decodable { let user: HostedUser }
        let data = try await request("GET", token: token, status: 200)
        let user = try JSONDecoder().decode(Response.self, from: data).user
        guard user.emailVerified else { throw HostedSessionError.invalidResponse }
        return user
    }

    public func revoke(_ token: String) async throws {
        _ = try await request("DELETE", token: token, status: 204)
    }

    /// Deletes the signed-in hosted account (FR-086). The account service also
    /// requires the current password: the bearer alone cannot delete it.
    /// `gate` is the gate of the session the deletion is asked in: the
    /// request does not start once it is closed (`GatedSend.Refused`).
    public func deleteAccount(_ token: String, password: String, deviceToken: String? = nil,
                              while gate: SessionGate? = nil) async throws {
        struct Body: Encodable {
            let accountDeletion: Deletion
            struct Deletion: Encodable {
                let password: String
                let confirmation: String
                let deviceToken: String?
                enum CodingKeys: String, CodingKey { case password, confirmation, deviceToken = "device_token" }
            }
            enum CodingKeys: String, CodingKey { case accountDeletion = "account_deletion" }
        }
        let body = try JSONEncoder().encode(Body(accountDeletion: .init(
            password: password, confirmation: "delete", deviceToken: deviceToken)))
        _ = try await request("POST", token: token, status: 204, url: deletionEndpoint, body: body, while: gate)
    }

    private var deletionEndpoint: URL {
        accountEndpoint.deletingLastPathComponent().appending(path: "account_deletion")
    }

    /// Each exchange mints a single-use grant. A retry must mint a new one, even when the
    /// workspace response was lost. Only the fixed account origin receives the reusable bearer.
    public func exchange(
        _ token: String, at workspace: URL, renewing: String? = nil, localPassword: String? = nil
    ) async throws -> OwnerSession {
        let url = try workspaceURL(workspace, operation: .exchangeHostedSession)
        do {
            return try await exchangeOnce(token, at: url, renewing: renewing, localPassword: localPassword)
        } catch let error as URLError where HTTPTransport.isTransient(error) {
            try Task.checkCancellation()
        } catch HostedSessionError.grantRejected {
            try Task.checkCancellation()
        }
        return try await exchangeOnce(token, at: url, renewing: renewing, localPassword: localPassword)
    }

    private func exchangeOnce(
        _ token: String, at url: URL, renewing: String?, localPassword: String?
    ) async throws -> OwnerSession {
        struct GrantResponse: Decodable { let grant: String }
        let grantsURL = accountEndpoint.deletingLastPathComponent().appending(path: "workspace_grants")
        let issued = try await request("POST", token: token, status: 201, url: grantsURL, body: Data("{}".utf8))
        let grant = try JSONDecoder().decode(GrantResponse.self, from: issued).grant
        guard grant != token, grant.hasPrefix("lwg_"), grant.utf8.count == 47,
              grant.utf8.dropFirst(4).allSatisfy(Self.isBase64URL) else { throw HostedSessionError.invalidResponse }

        let key = IdempotencyKey()
        let body = try localPassword.map { try JSONEncoder().encode(["local_password": $0]) }
        let data = try await request("POST", token: grant, status: 200, url: url, key: key, renewing: renewing, body: body)
        let result = try LeverageJSON.decoder().decode(CommandOutcome<OwnerSessionAnswer>.self, from: data)
        guard result.key == key.value, result.command == .createOwner || result.command == .signIn,
              case .shown(let owner) = try result.completedResult(), !owner.sessionToken.isEmpty
        else { throw HostedSessionError.invalidResponse }
        return owner
    }

    private func workspaceURL(_ workspace: URL, operation: ContractOperation) throws -> URL {
        guard workspace.scheme == "http", workspace.host == "127.0.0.1", let port = workspace.port,
              WorkspacePort.range.contains(port), workspace.user == nil, workspace.password == nil,
              workspace.path.isEmpty || workspace.path == "/", workspace.query == nil, workspace.fragment == nil
        else { throw HostedSessionError.invalidResponse }
        return workspace.appending(path: String(operation.path.dropFirst()))
    }

    private struct AccountProblem: Decodable {
        let error: String?
        let code: String?
    }

    /// The account service's own JSON error, if the reply is one.
    private static func accountProblem(in http: HTTPURLResponse, data: Data) -> AccountProblem? {
        guard http.mimeType == "application/json" else { return nil }
        return try? JSONDecoder().decode(AccountProblem.self, from: data)
    }

    /// The account service's own JSON error text, if the reply is one.
    private static func problem(in http: HTTPURLResponse, data: Data) -> String? {
        accountProblem(in: http, data: data)?.error
    }

    /// A deletion refusal's own text for the owner, or nil when the reply
    /// carries none, so the app shows its own line instead.
    private static func refusal(_ problem: AccountProblem?) -> String? {
        guard let text = problem?.error?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        return text
    }

    private static func isBase64URL(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
    }

    private func request(
        _ method: String, token: String? = nil, status: Int, url: URL? = nil,
        key: IdempotencyKey? = nil, renewing: String? = nil, body: Data? = nil, while gate: SessionGate? = nil
    ) async throws -> Data {
        var request = URLRequest(url: url ?? accountEndpoint, timeoutInterval: HTTPTransport.requestTimeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let key {
            request.setValue(key.value, forHTTPHeaderField: "Idempotency-Key")
            if let renewing { request.setValue(renewing, forHTTPHeaderField: "X-Leverage-Owner-Session") }
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (data, response) = gate == nil
            ? try await session.data(for: request, delegate: NoAccountRedirects.shared)
            : try await GatedSend.data(for: request, on: session, delegate: NoAccountRedirects.shared, while: gate)
        guard let http = response as? HTTPURLResponse else { throw HostedSessionError.invalidResponse }
        if key != nil, let error = try? LeverageJSON.decoder().decode(TransportError.self, from: data),
           error.status == http.statusCode {
            switch error.code {
            case .localPasswordRequired: throw HostedSessionError.localPasswordRequired
            case .localPasswordRateLimited:
                let seconds = http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
                throw HostedSessionError.localPasswordRateLimited(retryAfter: seconds.flatMap { $0 > 0 ? $0 : nil })
            case .deviceSessionExpired where renewing != nil: throw HostedSessionError.deviceSessionExpired
            default: break
            }
        }
        switch http.statusCode {
        case status: return data
        case 401 where key != nil: throw HostedSessionError.grantRejected
        case 401:
            // The deployed accounts endpoints use distinct JSON errors. A proxy may
            // also emit a JSON 401, so only the selected endpoint's refusal ends access.
            let rejection: String
            switch (method, url) {
            case ("POST", nil): rejection = "Check your email and password, and verify your email before signing in."
            case ("POST", deletionEndpoint): rejection = "Sign in to Leverage again."
            case ("POST", _): rejection = "A valid Leverage credential is required."
            default: rejection = "Sign in to Leverage again."
            }
            guard Self.problem(in: http, data: data) == rejection else { throw HostedSessionError.invalidResponse }
            throw HostedSessionError.rejected
        case 403 where key != nil: throw HostedSessionError.wrongOwner
        case 403 where url == deletionEndpoint
            && Self.accountProblem(in: http, data: data)?.code == "last_admin":
            throw HostedSessionError.lastAdmin
        case 403 where url == deletionEndpoint:
            guard Self.problem(in: http, data: data) == "Check your password." else {
                throw HostedSessionError.invalidResponse
            }
            throw HostedSessionError.passwordRejected
        case 409 where url == deletionEndpoint:
            let problem = Self.accountProblem(in: http, data: data)
            guard problem?.code == "subscription_running" else { throw HostedSessionError.invalidResponse }
            throw HostedSessionError.subscriptionRunning(message: Self.refusal(problem))
        case 503 where url == deletionEndpoint
            && Self.accountProblem(in: http, data: data)?.code == "billing_unavailable":
            throw HostedSessionError.billingUnavailable
        case 400, 422:
            guard url == registrationEndpoint, Self.problem(in: http, data: data) != nil else {
                throw HostedSessionError.invalidResponse
            }
            throw HostedSessionError.invalidRegistration
        case 429: throw HostedSessionError.rateLimited
        case 500...599: throw HostedSessionError.unavailable
        default: throw HostedSessionError.invalidResponse
        }
    }
}

/// Keep passwords and bearers on the endpoint selected for the operation.
final class NoAccountRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoAccountRedirects()
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) { completionHandler(nil) }
}

public enum WorkspacePort {
    public static let range = 47130...47139
}
