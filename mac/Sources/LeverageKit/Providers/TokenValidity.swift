import Foundation

/// What a token's validity reply says of the token.
public enum TokenVerdict: String, Equatable, Sendable {
    /// The provider took the token.
    case works
    /// The provider refused the token, or its reply says the key is blocked.
    case rejected
    /// The reply settles nothing: an unexpected status, or a body the
    /// token's reader cannot read where it decides.
    case noAnswer
}

/// A token's verdict from its validity reply, per reader kind (ADR 0022,
/// moved from the helper's token check). Pure: `ProviderHTTP` sends the
/// request, and the usage figures stay in the helper's `TokenReaders`. The
/// helper's Add and Verify read it today; a run's sign-in probe for a token
/// will (migration step 12).
public enum TokenValidity {
    /// The verdict of a validity reply with `status` and `body`, read by
    /// `reader`: 401 and 403 refuse the token, 200 takes it unless the
    /// reader is `xai_key` and the key is blocked or its flags cannot be
    /// read, and anything else settles nothing.
    public static func verdict(status: Int, body: Data, reader: TokenReaderKind?) -> TokenVerdict {
        switch status {
        case 401, 403: return .rejected
        case 200:
            guard reader == .xaiKey else { return .works }
            guard let blocked = xaiKeyBlocked(in: body) else { return .noAnswer }
            return blocked ? .rejected : .works
        default: return .noAnswer
        }
    }

    /// The verdict of `reply`, the validity reply for a token of `provider`.
    public static func verdict(of reply: ProviderHTTP.Response, provider: Provider) -> TokenVerdict {
        verdict(status: reply.status, body: reply.body, reader: provider.descriptor.api?.reader)
    }

    /// Whether an `xai_key` reply says the key is blocked: true when any of
    /// its three documented flags is true, false when each present flag is
    /// false, and nil for a body that is not an object or a flag that is
    /// not a Boolean.
    public static func xaiKeyBlocked(in body: Data) -> Bool? {
        guard let reply = (try? JSONDecoder().decode(JSONValue.self, from: body))?.objectValue else { return nil }
        let flags = ["api_key_blocked", "api_key_disabled", "team_blocked"].compactMap { reply[$0] }
        if flags.contains(.bool(true)) { return true }
        return flags.allSatisfy { $0 == .bool(false) } ? false : nil
    }
}
