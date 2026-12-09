import Foundation

/// The local line sent from the app to the helper's standard input.
public enum LocalHelperMessage: Sendable, HidesToken {
    case token(credentialID: UUID, provider: Provider, token: String)
    case forget(credentialID: UUID)
    /// Cancels an in-flight helper request without retiring or forgetting
    /// the credential so Resume / Retry remain available.
    case cancelRequest(requestID: UUID)
    /// Local-only OAuth authorization code pasted by the owner and handed
    /// directly to an interactive sign-in tool's standard input; never logged
    /// or sent to the API.
    case signInCode(credentialID: UUID, code: String)
    /// The Mac's hosted session, which the app reads from its Keychain item
    /// and gives the helper it launched, at that helper's start (FR-188). A
    /// helper someone else started never has it.
    case hostedSession(token: String)
    /// The helper's own token, which the app issued for the helper it
    /// launches and writes as the first line of that helper's standard
    /// input, before any other message. It is never in an environment: any
    /// process of the same user can read another's startup environment.
    /// The helper reads it once at start and ignores it after that.
    case helperToken(token: String)

    public enum CodingError: Error, Equatable, Sendable {
        case invalidLine
    }

    /// How long the helper keeps a pasted token in memory, from when it
    /// arrives, for the Add request that checks it (CR-9).
    public static let pastedTokenLifetime: Duration = .seconds(60)
    /// Maximum UTF-8 byte length of a pasted OAuth authorization code.
    public static let maxSignInCodeBytes = 4096

    /// Validates an OAuth authorization code at UTF-8 byte and Unicode scalar
    /// level so CRLF grapheme clusters (`\r\n`), control bytes (`< 0x20`,
    /// `0x7F`), Unicode line/paragraph separators (`U+0085`, `U+2028`,
    /// `U+2029`), empty strings, and oversized inputs are all rejected.
    public static func isValidSignInCode(_ code: String) -> Bool {
        !code.isEmpty
            && code.utf8.count <= maxSignInCodeBytes
            && code.utf8.allSatisfy { $0 >= 0x20 && $0 != 0x7F }
            && !code.unicodeScalars.contains {
                $0.value == 0x0085 || $0.value == 0x2028 || $0.value == 0x2029
            }
    }

    public var fieldsWithoutToken: [(String, String)] {
        var fields = [("kind", kind.rawValue)]
        if let credentialID { fields.append(("credentialID", credentialID.uuidString)) }
        if let requestID { fields.append(("requestID", requestID.uuidString)) }
        return fields
    }

    /// A UTF-8 JSON object without its terminating LF. Only the local channel
    /// encodes this value.
    public func encodeLine() throws -> Data {
        let message: WireMessage
        switch self {
        case .token(let id, let provider, let token):
            guard provider.kind == .apiToken else { throw CodingError.invalidLine }
            message = WireMessage(version: kind.version, kind: kind, credentialID: id, requestID: nil,
                                  provider: provider, token: token, code: nil)
        case .forget(let id):
            message = WireMessage(version: kind.version, kind: kind, credentialID: id, requestID: nil,
                                  provider: nil, token: nil, code: nil)
        case .cancelRequest(let requestID):
            message = WireMessage(version: kind.version, kind: kind, credentialID: nil, requestID: requestID,
                                  provider: nil, token: nil, code: nil)
        case .signInCode(let id, let code):
            guard Self.isValidSignInCode(code) else {
                throw CodingError.invalidLine
            }
            message = WireMessage(version: kind.version, kind: kind, credentialID: id, requestID: nil,
                                  provider: nil, token: nil, code: code)
        case .hostedSession(let token), .helperToken(let token):
            guard !token.isEmpty else { throw CodingError.invalidLine }
            message = WireMessage(version: kind.version, kind: kind, credentialID: nil, requestID: nil,
                                  provider: nil, token: token, code: nil)
        }
        guard let data = try? JSONEncoder().encode(message) else { throw CodingError.invalidLine }
        return data
    }

    public static func decodeLine(_ line: Data) throws -> Self {
        // Errors are safe to print even if the decoder rejected a field that
        // held a token or a caller supplied an arbitrary line.
        guard !line.contains(0x0A), !line.contains(0x0D),
              let message = try? JSONDecoder().decode(WireMessage.self, from: line),
              message.version == message.kind.version else {
            throw CodingError.invalidLine
        }
        switch message.kind {
        case .token:
            guard let id = message.credentialID, message.requestID == nil,
                  let provider = message.provider, provider.kind == .apiToken,
                  let token = message.token, message.code == nil else {
                throw CodingError.invalidLine
            }
            return .token(credentialID: id, provider: provider, token: token)
        case .forget:
            guard let id = message.credentialID, message.requestID == nil,
                  message.provider == nil, message.token == nil, message.code == nil else {
                throw CodingError.invalidLine
            }
            return .forget(credentialID: id)
        case .cancelRequest:
            guard message.credentialID == nil, let requestID = message.requestID,
                  message.provider == nil, message.token == nil, message.code == nil else {
                throw CodingError.invalidLine
            }
            return .cancelRequest(requestID: requestID)
        case .signInCode:
            guard let id = message.credentialID, message.requestID == nil,
                  message.provider == nil, message.token == nil,
                  let code = message.code, Self.isValidSignInCode(code) else {
                throw CodingError.invalidLine
            }
            return .signInCode(credentialID: id, code: code)
        case .hostedSession:
            guard message.credentialID == nil, message.requestID == nil,
                  message.provider == nil, let token = message.token, !token.isEmpty, message.code == nil
            else { throw CodingError.invalidLine }
            return .hostedSession(token: token)
        case .helperToken:
            guard message.credentialID == nil, message.requestID == nil,
                  message.provider == nil, let token = message.token, !token.isEmpty, message.code == nil
            else { throw CodingError.invalidLine }
            return .helperToken(token: token)
        }
    }

    private var kind: Kind {
        switch self {
        case .token: return .token
        case .forget: return .forget
        case .cancelRequest: return .cancelRequest
        case .signInCode: return .signInCode
        case .hostedSession: return .hostedSession
        case .helperToken: return .helperToken
        }
    }

    private var credentialID: UUID? {
        switch self {
        case .token(let id, _, _), .forget(let id), .signInCode(let id, _): return id
        case .cancelRequest, .hostedSession, .helperToken: return nil
        }
    }

    private var requestID: UUID? {
        switch self {
        case .cancelRequest(let id): return id
        case .token, .forget, .signInCode, .hostedSession, .helperToken: return nil
        }
    }

    private enum Kind: String, Codable {
        case token
        case forget
        case cancelRequest = "cancel_request"
        case signInCode = "sign_in_code"
        case hostedSession = "hosted_session"
        case helperToken = "helper_token"

        // An older helper must refuse a token line whose provider it would ignore.
        var version: Int { self == .token ? 2 : 1 }
    }

    private struct WireMessage: Codable {
        let version: Int
        let kind: Kind
        let credentialID: UUID?
        let requestID: UUID?
        let provider: Provider?
        let token: String?
        let code: String?

        enum CodingKeys: String, CodingKey {
            case version, kind, provider, token, code
            case credentialID = "credential_id"
            case requestID = "request_id"
        }
    }
}
