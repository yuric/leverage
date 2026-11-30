import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum HostedSessionError: Error, Equatable, Sendable {
    case rejected, grantRejected, onlineRequired, wrongOwner, rateLimited, unavailable, invalidResponse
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
    public var fieldsWithoutToken: [(String, String)] { [] }
}

public struct HostedSessionClient: Sendable {
    private static let origin = URL(string: "https://accounts.ageoflever.com")!
    public static var signupURL: URL { origin.appending(path: "signup") }
    public static var recoveryURL: URL { origin.appending(path: "forgot-password") }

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

    public func signIn(_ credentials: SignInRequest) async throws -> HostedLogin {
        let data = try await request("POST", status: 201, body: JSONEncoder().encode(["session": credentials]))
        let login = try JSONDecoder().decode(HostedLogin.self, from: data)
        guard login.user.emailVerified, !login.token.isEmpty else { throw HostedSessionError.rejected }
        return login
    }

    public func validate(_ token: String) async throws -> HostedUser {
        struct Response: Decodable { let user: HostedUser }
        let data = try await request("GET", token: token, status: 200)
        let user = try JSONDecoder().decode(Response.self, from: data).user
        guard user.emailVerified else { throw HostedSessionError.rejected }
        return user
    }

    public func revoke(_ token: String) async throws {
        _ = try await request("DELETE", token: token, status: 204)
    }

    /// Each exchange mints a single-use grant. A retry must mint a new one, even when the
    /// workspace response was lost. Only the fixed account origin receives the reusable bearer.
    public func exchange(_ token: String, at workspace: URL, renewing: String? = nil) async throws -> OwnerSession {
        guard workspace.scheme == "http", workspace.host == "127.0.0.1", let port = workspace.port,
              WorkspacePort.range.contains(port), workspace.user == nil, workspace.password == nil,
              workspace.path.isEmpty || workspace.path == "/", workspace.query == nil, workspace.fragment == nil
        else { throw HostedSessionError.invalidResponse }
        do {
            return try await exchangeOnce(token, at: workspace, renewing: renewing)
        } catch let error as URLError where HTTPTransport.isTransient(error) {
            try Task.checkCancellation()
        } catch HostedSessionError.grantRejected {
            try Task.checkCancellation()
        }
        return try await exchangeOnce(token, at: workspace, renewing: renewing)
    }

    private func exchangeOnce(_ token: String, at workspace: URL, renewing: String?) async throws -> OwnerSession {
        struct GrantResponse: Decodable { let grant: String }
        let grantsURL = accountEndpoint.deletingLastPathComponent().appending(path: "workspace_grants")
        let issued = try await request("POST", token: token, status: 201, url: grantsURL, body: Data("{}".utf8))
        let grant = try JSONDecoder().decode(GrantResponse.self, from: issued).grant
        guard grant != token, grant.hasPrefix("lwg_"), grant.utf8.count == 47,
              grant.utf8.dropFirst(4).allSatisfy(Self.isBase64URL) else { throw HostedSessionError.invalidResponse }

        let key = IdempotencyKey()
        let path = String(ContractOperation.exchangeHostedSession.path.dropFirst())
        let data = try await request("POST", token: grant, status: 200, url: workspace.appending(path: path), key: key, renewing: renewing)
        let result = try LeverageJSON.decoder().decode(CommandOutcome<OwnerSessionAnswer>.self, from: data)
        guard result.key == key.value, result.command == .createOwner || result.command == .signIn,
              case .shown(let owner) = try result.completedResult(), !owner.sessionToken.isEmpty
        else { throw HostedSessionError.invalidResponse }
        return owner
    }

    private static func isBase64URL(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
    }

    private func request(
        _ method: String, token: String? = nil, status: Int, url: URL? = nil,
        key: IdempotencyKey? = nil, renewing: String? = nil, body: Data? = nil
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
        let (data, response) = try await session.data(for: request, delegate: NoAccountRedirects.shared)
        guard let http = response as? HTTPURLResponse else { throw HostedSessionError.invalidResponse }
        switch http.statusCode {
        case status: return data
        case 401 where key != nil: throw HostedSessionError.grantRejected
        case 401: throw HostedSessionError.rejected
        case 403 where key != nil: throw HostedSessionError.wrongOwner
        case 429: throw HostedSessionError.rateLimited
        case 500...599: throw HostedSessionError.unavailable
        default: throw HostedSessionError.invalidResponse
        }
    }
}

/// Keep passwords and bearers on the endpoint selected for the operation.
private final class NoAccountRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoAccountRedirects()
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) { completionHandler(nil) }
}

public enum WorkspacePort {
    public static let range = 47130...47139
}
