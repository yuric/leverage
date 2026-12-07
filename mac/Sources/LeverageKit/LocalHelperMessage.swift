import Foundation

/// The local line sent from the app to the helper's standard input.
public enum LocalHelperMessage: Sendable, HidesToken {
    case token(credentialID: UUID, provider: Provider, token: String)
    case forget(credentialID: UUID)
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

    public var fieldsWithoutToken: [(String, String)] {
        guard let credentialID else { return [("kind", kind.rawValue)] }
        return [("kind", kind.rawValue), ("credentialID", credentialID.uuidString)]
    }

    /// A UTF-8 JSON object without its terminating LF. Only the local channel
    /// encodes this value.
    public func encodeLine() throws -> Data {
        let message: WireMessage
        switch self {
        case .token(let id, let provider, let token):
            guard provider.kind == .apiToken else { throw CodingError.invalidLine }
            message = WireMessage(version: kind.version, kind: kind, credentialID: id, provider: provider, token: token)
        case .forget(let id):
            message = WireMessage(version: kind.version, kind: kind, credentialID: id, provider: nil, token: nil)
        case .hostedSession(let token), .helperToken(let token):
            guard !token.isEmpty else { throw CodingError.invalidLine }
            message = WireMessage(version: kind.version, kind: kind, credentialID: nil, provider: nil, token: token)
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
            guard let id = message.credentialID, let provider = message.provider, provider.kind == .apiToken,
                  let token = message.token else {
                throw CodingError.invalidLine
            }
            return .token(credentialID: id, provider: provider, token: token)
        case .forget:
            guard let id = message.credentialID else { throw CodingError.invalidLine }
            return .forget(credentialID: id)
        case .hostedSession:
            guard message.credentialID == nil, message.provider == nil, let token = message.token, !token.isEmpty
            else { throw CodingError.invalidLine }
            return .hostedSession(token: token)
        case .helperToken:
            guard message.credentialID == nil, message.provider == nil, let token = message.token, !token.isEmpty
            else { throw CodingError.invalidLine }
            return .helperToken(token: token)
        }
    }

    private var kind: Kind {
        switch self {
        case .token: return .token
        case .forget: return .forget
        case .hostedSession: return .hostedSession
        case .helperToken: return .helperToken
        }
    }

    private var credentialID: UUID? {
        switch self {
        case .token(let id, _, _), .forget(let id): return id
        case .hostedSession, .helperToken: return nil
        }
    }

    private enum Kind: String, Codable {
        case token
        case forget
        case hostedSession = "hosted_session"
        case helperToken = "helper_token"

        // An older helper must refuse a token line whose provider it would ignore.
        var version: Int { self == .token ? 2 : 1 }
    }

    private struct WireMessage: Codable {
        let version: Int
        let kind: Kind
        let credentialID: UUID?
        let provider: Provider?
        let token: String?

        enum CodingKeys: String, CodingKey {
            case version, kind, provider, token
            case credentialID = "credential_id"
        }
    }
}
