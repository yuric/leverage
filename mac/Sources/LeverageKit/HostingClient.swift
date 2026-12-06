import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The hosting service's control API, as docs/hosted-apps/hosting-api.md
// gives it ("Mac calls"): push grants, deploys, a task's app, Share and
// Remove app. Every call carries a short-lived hosting token as its bearer
// (FR-188), minted at the account service from the Mac's hosted session.
// The session itself goes only to the account service, never to the
// hosting service's host; it is read for each call and not kept here.

/// The app object of the hosting service (hosting-api.md, "The app object").
public struct HostedApp: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case reserved, live, removing, removed
    }

    public let appID: String
    public let name: String
    public let address: String
    public let state: State
    public let shared: Bool
    public let databaseFull: Bool
    public let liveImageDigest: String?
    public let deployedAt: String?

    public init(
        appID: String, name: String, address: String, state: State, shared: Bool, databaseFull: Bool,
        liveImageDigest: String? = nil, deployedAt: String? = nil
    ) {
        self.appID = appID
        self.name = name
        self.address = address
        self.state = state
        self.shared = shared
        self.databaseFull = databaseFull
        self.liveImageDigest = liveImageDigest
        self.deployedAt = deployedAt
    }

    enum CodingKeys: String, CodingKey {
        case name, address, state, shared
        case appID = "app_id"
        case databaseFull = "database_full"
        case liveImageDigest = "live_image_digest"
        case deployedAt = "deployed_at"
    }
}

/// The stack's manifest as a push grant names it (FR-171).
public struct HostedManifest: Codable, Equatable, Sendable {
    public enum Stack: String, Codable, Sendable {
        case webApp = "web_app"
        case staticSite = "static_site"
    }

    public let stack: Stack
    public let port: Int?
    public let healthCheckPath: String?
    public let database: Bool?

    public init(stack: Stack, port: Int? = nil, healthCheckPath: String? = nil, database: Bool? = nil) {
        self.stack = stack
        self.port = port
        self.healthCheckPath = healthCheckPath
        self.database = database
    }

    enum CodingKeys: String, CodingKey {
        case stack, port, database
        case healthCheckPath = "health_check_path"
    }

    /// For a static site the three other fields are absent, not null.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(stack, forKey: .stack)
        try container.encodeIfPresent(port, forKey: .port)
        try container.encodeIfPresent(healthCheckPath, forKey: .healthCheckPath)
        try container.encodeIfPresent(database, forKey: .database)
    }
}

/// `POST /v1/push-grants`'s body.
public struct PushGrantRequest: Codable, Equatable, Sendable {
    public let workspaceID: String
    public let taskID: String
    public let actionID: String
    public let imageDigest: String
    public let catalogEntry: HostedCatalogEntry?
    public let manifest: HostedManifest

    public init(
        workspaceID: UUID, taskID: UUID, actionID: UUID, imageDigest: String, catalogEntry: HostedCatalogEntry?,
        manifest: HostedManifest
    ) {
        self.workspaceID = workspaceID.contractString
        self.taskID = taskID.contractString
        self.actionID = actionID.contractString
        self.imageDigest = imageDigest
        self.catalogEntry = catalogEntry
        self.manifest = manifest
    }

    enum CodingKeys: String, CodingKey {
        case manifest
        case workspaceID = "workspace_id"
        case taskID = "task_id"
        case actionID = "action_id"
        case imageDigest = "image_digest"
        case catalogEntry = "catalog_entry"
    }

    /// `catalog_entry` is written as null when there is none.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(workspaceID, forKey: .workspaceID)
        try container.encode(taskID, forKey: .taskID)
        try container.encode(actionID, forKey: .actionID)
        try container.encode(imageDigest, forKey: .imageDigest)
        try container.encode(catalogEntry, forKey: .catalogEntry)
        try container.encode(manifest, forKey: .manifest)
    }
}

/// Registry credentials a grant carries: a secret, kept in memory only.
public struct RegistryCredentials: Codable, Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible {
    public let username: String
    public let password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }

    public var description: String { "RegistryCredentials(username: \(username), password: [removed])" }
    public var debugDescription: String { description }
}

/// `POST /v1/push-grants`'s answer.
public struct PushGrant: Codable, Equatable, Sendable {
    public let grantID: String
    public let imageDigest: String
    public let newApp: Bool
    public let app: HostedApp
    public let registry: String
    public let repository: String
    public let credentials: RegistryCredentials
    public let expiresAt: String

    public init(
        grantID: String, imageDigest: String, newApp: Bool, app: HostedApp, registry: String, repository: String,
        credentials: RegistryCredentials, expiresAt: String
    ) {
        self.grantID = grantID
        self.imageDigest = imageDigest
        self.newApp = newApp
        self.app = app
        self.registry = registry
        self.repository = repository
        self.credentials = credentials
        self.expiresAt = expiresAt
    }

    enum CodingKeys: String, CodingKey {
        case app, registry, repository, credentials
        case grantID = "grant_id"
        case imageDigest = "image_digest"
        case newApp = "new_app"
        case expiresAt = "expires_at"
    }
}

/// The deploy object (hosting-api.md, "The deploy object").
public struct HostedDeploy: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case queued, running, succeeded, failed
    }

    /// The deploy's steps in order, which the Live app card folds into its
    /// four (hosting-api.md's table).
    public enum Step: String, Codable, Sendable {
        case image, database, function, migrate
        case healthCheck = "health_check"
        case `switch`, cleanup, receipt
    }

    public struct Failure: Codable, Equatable, Sendable {
        public let code: String
        public let message: String

        public init(code: String, message: String) {
            self.code = code
            self.message = message
        }
    }

    public let deployID: String
    public let grantID: String
    public let imageDigest: String
    public let state: State
    public let step: Step?
    public let failure: Failure?
    public let receipt: DeployReceipt?
    /// The receipt object's text as the hosting service wrote it, which
    /// goes to the server byte for byte (FR-178); set by `HostingClient`.
    public var receiptJSON: Data?

    public init(
        deployID: String, grantID: String, imageDigest: String, state: State, step: Step?, failure: Failure? = nil,
        receipt: DeployReceipt? = nil, receiptJSON: Data? = nil
    ) {
        self.deployID = deployID
        self.grantID = grantID
        self.imageDigest = imageDigest
        self.state = state
        self.step = step
        self.failure = failure
        self.receipt = receipt
        self.receiptJSON = receiptJSON
    }

    /// The deploy as `data` gives it, with its receipt's text. A receipt
    /// whose text cannot be found alone in the answer makes the answer
    /// unreadable.
    static func read(_ data: Data) throws -> HostedDeploy {
        var deploy = try JSONDecoder().decode(HostedDeploy.self, from: data)
        if deploy.receipt != nil {
            guard let text = RawJSON.member("receipt", in: data) else { throw HostingError.unreachable }
            deploy.receiptJSON = text
        }
        return deploy
    }

    enum CodingKeys: String, CodingKey {
        case state, step, failure, receipt
        case deployID = "deploy_id"
        case grantID = "grant_id"
        case imageDigest = "image_digest"
    }

    /// The cause Report deploy failed gives for a failure code, or nil for
    /// `superseded`, whose newer deploy is the one that counts
    /// (hosting-api.md's mapping table). An unknown code is `internal`.
    public static func failureCause(forCode code: String) -> DeployFailureCause? {
        switch code {
        case "image_not_found", "image_invalid": return .pushFailed
        case "migration_failed", "health_check_failed": return .healthCheckFailed
        case "superseded": return nil
        default: return .hostingUnreachable
        }
    }
}

/// `POST …/app/remove`'s answer.
public struct HostedRemoval: Codable, Equatable, Sendable {
    public struct Progress: Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable { case running, done }
        public enum Scope: String, Codable, Sendable { case app, deploy }
        public let state: State
        public let scope: Scope

        public init(state: State, scope: Scope) {
            self.state = state
            self.scope = scope
        }
    }

    public let removal: Progress
    public let app: HostedApp

    public init(removal: Progress, app: HostedApp) {
        self.removal = removal
        self.app = app
    }
}

/// Why a control API call failed.
public enum HostingError: Error, Equatable, Sendable {
    /// No hosted session on this Mac, or no control host configured.
    case notSignedIn
    case notConfigured
    /// The hosting service answered with an error code (hosting-api.md,
    /// "Error codes").
    case refused(status: Int, code: String)
    /// No answer, or one that could not be read.
    case unreachable

    /// A status a client retries with backoff: 429, 500, 502 and 503.
    public var isWorthRetrying: Bool {
        switch self {
        case .refused(let status, _): return [429, 500, 502, 503].contains(status)
        case .unreachable: return true
        case .notSignedIn, .notConfigured: return false
        }
    }

    public var code: String? {
        if case .refused(_, let code) = self { return code }
        return nil
    }
}

/// The control API's calls, so the helper's tests can answer them in memory
/// or through a stand-in hosting service.
public protocol HostingAPI: Sendable {
    func requestPushGrant(_ body: PushGrantRequest) async throws -> PushGrant
    func startDeploy(grantID: String, imageDigest: String) async throws -> HostedDeploy
    func readDeploy(_ deployID: String) async throws -> HostedDeploy
    func readApp(workspaceID: UUID, taskID: UUID) async throws -> HostedApp
    /// `sequence`: the request's change sequence, which the service holds
    /// later Shares to; nil sends none (hosting-api.md, Set share).
    func setShare(workspaceID: UUID, taskID: UUID, actionID: UUID, shared: Bool, sequence: Int?) async throws
        -> HostedApp
    func removeApp(workspaceID: UUID, taskID: UUID, actionID: UUID, grantID: String?) async throws -> HostedRemoval
    /// Rename a task's app (HA-28, FR-205): `prefix` as the owner typed it,
    /// and `sequence`, the request's change sequence from Share's sequence
    /// space, so a retry never draws a second name (hosting-api.md).
    func renameApp(workspaceID: UUID, taskID: UUID, actionID: UUID, prefix: String, sequence: Int) async throws
        -> HostedApp
    /// This API with every request it starts bound to `gate`, one
    /// signed-in session's (`SessionGate`).
    func sending(while gate: SessionGate) -> any HostingAPI
}

extension HostingAPI {
    /// An API that sends nothing of a session's has nothing to gate.
    public func sending(while gate: SessionGate) -> any HostingAPI { self }
}

/// A hosting token minted from one session, until it expires. Only a
/// digest of the session is kept, to tell when the session changed.
final class HostingTokenCache: @unchecked Sendable {
    private struct Minted {
        let sessionDigest: String
        let token: String
        let expiresAt: Date
    }

    /// A token is reused until this long before its `expires_at`.
    static let margin: TimeInterval = 60

    private let lock = NSLock()
    private var minted: Minted?

    /// The cached token for `session`, if one is left with its margin.
    func token(for session: String, now: Date = Date()) -> String? {
        let digest = SHA256Hasher.hex(Data(session.utf8))
        return lock.withLock {
            guard let minted, minted.sessionDigest == digest,
                  minted.expiresAt.timeIntervalSince(now) > Self.margin else { return nil }
            return minted.token
        }
    }

    func store(_ token: String, for session: String, expiresAt: Date) {
        let digest = SHA256Hasher.hex(Data(session.utf8))
        lock.withLock { minted = Minted(sessionDigest: digest, token: token, expiresAt: expiresAt) }
    }

    func drop(_ token: String) {
        lock.withLock { if minted?.token == token { minted = nil } }
    }
}

/// `HostingAPI` over HTTP. `session` is asked for the hosted session on
/// every call (FR-188); nil fails the call `notSignedIn`. The session is
/// sent only to the account service (`POST /hosting_tokens`), which
/// answers a token for the hosting service alone; that token, kept until
/// a minute before it expires, is the only bearer the hosting service sees.
public struct HostingClient: HostingAPI {
    public let baseURL: URL
    private let accountsURL: URL
    private let session: @Sendable () -> String?
    private let urlSession: URLSession
    private let tokens = HostingTokenCache()
    private var gate: SessionGate?

    public func sending(while gate: SessionGate) -> any HostingAPI {
        var bound = self
        bound.gate = gate
        return bound
    }

    public init(
        baseURL: URL, session: @escaping @Sendable () -> String?,
        urlSession: URLSession = HTTPTransport.uncachedSession,
        accountsURL: URL? = nil
    ) {
        self.baseURL = baseURL
        self.session = session
        self.urlSession = urlSession
        self.accountsURL = accountsURL ?? HostedSessionClient.origin
    }

    public func requestPushGrant(_ body: PushGrantRequest) async throws -> PushGrant {
        try await send("POST", "v1/push-grants", body: body)
    }

    public func startDeploy(grantID: String, imageDigest: String) async throws -> HostedDeploy {
        try deploy(try await sendForData("POST", "v1/deploys", body: ["grant_id": grantID, "image_digest": imageDigest]))
    }

    public func readDeploy(_ deployID: String) async throws -> HostedDeploy {
        try deploy(try await sendForData("GET", "v1/deploys/\(deployID)", body: Optional<[String: String]>.none))
    }

    private func deploy(_ data: Data) throws -> HostedDeploy {
        do {
            return try HostedDeploy.read(data)
        } catch {
            throw HostingError.unreachable
        }
    }

    public func readApp(workspaceID: UUID, taskID: UUID) async throws -> HostedApp {
        let answer: AppAnswer = try await send(
            "GET", Self.appPath(workspaceID, taskID), body: Optional<[String: String]>.none)
        return answer.app
    }

    public func setShare(workspaceID: UUID, taskID: UUID, actionID: UUID, shared: Bool, sequence: Int?) async throws
        -> HostedApp {
        let answer: AppAnswer = try await send(
            "PUT", Self.appPath(workspaceID, taskID) + "/share",
            body: ShareBody(actionID: actionID.contractString, shared: shared, shareSequence: sequence))
        return answer.app
    }

    public func removeApp(workspaceID: UUID, taskID: UUID, actionID: UUID, grantID: String?) async throws
        -> HostedRemoval {
        try await send(
            "POST", Self.appPath(workspaceID, taskID) + "/remove",
            body: RemoveBody(actionID: actionID.contractString, grantID: grantID))
    }

    public func renameApp(workspaceID: UUID, taskID: UUID, actionID: UUID, prefix: String, sequence: Int) async throws
        -> HostedApp {
        let answer: AppAnswer = try await send(
            "PUT", Self.appPath(workspaceID, taskID) + "/name",
            body: RenameBody(actionID: actionID.contractString, prefix: prefix, renameSequence: sequence))
        return answer.app
    }

    static func appPath(_ workspaceID: UUID, _ taskID: UUID) -> String {
        "v1/workspaces/\(workspaceID.contractString)/tasks/\(taskID.contractString)/app"
    }

    private struct AppAnswer: Decodable { let app: HostedApp }

    /// A nil `shareSequence` is left out of the body.
    private struct ShareBody: Encodable {
        let actionID: String
        let shared: Bool
        let shareSequence: Int?
        enum CodingKeys: String, CodingKey {
            case shared
            case actionID = "action_id"
            case shareSequence = "share_sequence"
        }
    }

    private struct RenameBody: Encodable {
        let actionID: String
        let prefix: String
        let renameSequence: Int
        enum CodingKeys: String, CodingKey {
            case prefix
            case actionID = "action_id"
            case renameSequence = "rename_sequence"
        }
    }

    private struct RemoveBody: Encodable {
        let actionID: String
        let grantID: String?
        enum CodingKeys: String, CodingKey {
            case actionID = "action_id"
            case grantID = "grant_id"
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(actionID, forKey: .actionID)
            try container.encode(grantID, forKey: .grantID)
        }
    }

    private struct ErrorAnswer: Decodable {
        struct Body: Decodable { let code: String }
        let error: Body
    }

    private func send<Body: Encodable, Answer: Decodable>(_ method: String, _ path: String, body: Body?) async throws
        -> Answer {
        let data = try await sendForData(method, path, body: body)
        do {
            return try JSONDecoder().decode(Answer.self, from: data)
        } catch {
            throw HostingError.unreachable
        }
    }

    /// The body of a 2xx answer; any other status throws its error code.
    /// A 401 `session_invalid` drops the hosting token and tries once more
    /// with a new one.
    private func sendForData<Body: Encodable>(_ method: String, _ path: String, body: Body?) async throws -> Data {
        guard let sessionToken = session(), !sessionToken.isEmpty else { throw HostingError.notSignedIn }
        let encoded = try body.map { try JSONEncoder().encode($0) }
        var retried = false
        while true {
            let token = try await hostingToken(for: sessionToken)
            var request = URLRequest(url: baseURL.appending(path: path))
            request.httpMethod = method
            request.timeoutInterval = HTTPTransport.requestTimeout
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let encoded {
                request.httpBody = encoded
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, status) = try await perform(request)
            if (200..<300).contains(status) { return data }
            let code = (try? JSONDecoder().decode(ErrorAnswer.self, from: data))?.error.code ?? "internal"
            if status == 401, code == "session_invalid", !retried {
                tokens.drop(token)
                retried = true
                continue
            }
            throw HostingError.refused(status: status, code: code)
        }
    }

    // Started through `GatedSend`, as HTTPTransport, so it builds on
    // Linux's FoundationNetworking too and, bound to a session's gate,
    // never starts once that session is over. A redirect is never
    // followed, so a bearer stays on the host it was meant for.
    private func perform(_ request: URLRequest) async throws -> (Data, Int) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await GatedSend.data(
                for: request, on: urlSession, delegate: NoAccountRedirects.shared, while: gate)
        } catch is GatedSend.Refused {
            throw CancellationError()
        } catch {
            throw HostingError.unreachable
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw HostingError.unreachable }
        return (data, status)
    }

    // MARK: - The hosting token

    private struct MintAnswer: Decodable {
        let token: String
        let audience: String
        let expiresAt: String
        enum CodingKeys: String, CodingKey {
            case token, audience
            case expiresAt = "expires_at"
        }
    }

    /// The longest hosting token the Mac accepts (hosting-api.md, "Mint a
    /// hosting token"). The token is otherwise opaque: no prefix or inner
    /// shape is checked, only that it is safe to send as a bearer.
    public static let maxTokenLength = 512

    private static func isTokenCharacter(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
            || byte == 45 || byte == 95 || byte == 46
    }

    private static func date(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return fractional.date(from: text) ?? plain.date(from: text)
    }

    /// The hosting token minted from `sessionToken`: the cached one, or a
    /// new one from the account service.
    private func hostingToken(for sessionToken: String) async throws -> String {
        if let cached = tokens.token(for: sessionToken) { return cached }
        var request = URLRequest(url: accountsURL.appending(path: "hosting_tokens"))
        request.httpMethod = "POST"
        request.timeoutInterval = HTTPTransport.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{}".utf8)
        let (data, status) = try await perform(request)
        switch status {
        case 201: break
        case 401: throw HostingError.refused(status: 401, code: "session_invalid")
        case 429, 500...599: throw HostingError.refused(status: status, code: "account_service_unavailable")
        default: throw HostingError.unreachable
        }
        guard let answer = try? JSONDecoder().decode(MintAnswer.self, from: data),
              answer.audience == "leverage-hosting", answer.token != sessionToken,
              !answer.token.isEmpty, answer.token.utf8.count <= Self.maxTokenLength,
              answer.token.utf8.allSatisfy(Self.isTokenCharacter),
              let expiresAt = Self.date(answer.expiresAt)
        else { throw HostingError.unreachable }
        tokens.store(answer.token, for: sessionToken, expiresAt: expiresAt)
        return answer.token
    }
}
