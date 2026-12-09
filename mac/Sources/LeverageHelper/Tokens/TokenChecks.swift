import Foundation
import LeverageKit

struct TokenChecks: Sendable {
    let pending: PendingTokens
    let vault: any TokenVault
    let http: ProviderHTTP
    let timeout: Duration
    /// Marks a saved token with the workspace (`CredentialCleanup.tokenSaved`).
    var cleanup: CredentialCleanup? = nil

    func run(_ provider: Provider, credentialID: UUID, adding: Bool, check: inout CheckRun) async -> HelperRequestResult {
        await check.report(HelperCheckProgress(check: .tokenWorks, state: .waiting))
        switch await token(for: provider, credentialID: credentialID, adding: adding) {
        case .failure(let failure):
            return Task.isCancelled ? check.result(.failed) : await check.fail(.tokenWorks, failure.failure)
        case .success(let token):
            return await verify(token, credentialID: credentialID, adding: adding, check: &check)
        }
    }

    /// A check failure, as an `Error` so that it fits a `Result`.
    struct Failed: Error { let failure: HelperCheckFailure }

    /// The token to check: the pasted one for an Add, which waits in memory
    /// for a short time only, or the saved one for a Verify.
    func token(for provider: Provider, credentialID: UUID, adding: Bool) async -> Result<ProviderToken, Failed> {
        let token: ProviderToken?
        if adding {
            token = await pending.take(credentialID: credentialID)
        } else {
            do {
                token = try vault.read(credentialID: credentialID)
            } catch {
                return .failure(Failed(failure: TokenVaultFailure.checkFailure(for: error)))
            }
        }
        guard let token else { return .failure(Failed(failure: adding ? .timedOut : .notSignedIn)) }
        guard token.provider == provider else { return .failure(Failed(failure: .providerMismatch)) }
        guard !token.value.isEmpty else { return .failure(Failed(failure: .rejected)) }
        return .success(token)
    }

    /// One small request confirms the token works; a passing Add saves it.
    func verify(
        _ token: ProviderToken, credentialID: UUID, adding: Bool, check: inout CheckRun
    ) async -> HelperRequestResult {
        await check.report(HelperCheckProgress(check: .tokenWorks, state: .running))
        do {
            try Task.checkCancellation()
            let reply = try await http.get(token.provider, token: token.value, timeout: timeout)
            if let failure = Self.failure(of: reply, provider: token.provider) {
                let secrets = [token.value] + Redaction.pathSecrets([FileManager.default.homeDirectoryForCurrentUser.path])
                let detail = Self.failureDetail(of: reply, provider: token.provider, removing: secrets)
                return await check.fail(.tokenWorks, failure, detail: detail)
            }
            try Task.checkCancellation()
            if adding {
                do {
                    try vault.store(token, credentialID: credentialID)
                } catch {
                    return await check.fail(.tokenWorks, TokenVaultFailure.checkFailure(for: error))
                }
                cleanup?.tokenSaved(credentialID)
            }
            await check.pass(.tokenWorks)
            return check.result(.finished)
        } catch {
            if Task.isCancelled || error is CancellationError { return check.result(.failed) }
            return await check.fail(.tokenWorks, (error as? ProviderHTTP.Failure)?.checkFailure ?? .noAnswer)
        }
    }

    /// The check's failure for the token's verdict (LeverageKit's
    /// `TokenValidity`), or nil when the token works.
    private static func failure(of reply: ProviderHTTP.Response, provider: Provider) -> HelperCheckFailure? {
        switch TokenValidity.verdict(of: reply, provider: provider) {
        case .works: nil
        case .rejected: .rejected
        case .noAnswer: .noAnswer
        }
    }

    private static func failureDetail(
        of reply: ProviderHTTP.Response, provider: Provider, removing secrets: [String]
    ) -> String? {
        let message = extractedMessage(of: reply.body, provider: provider)
        let raw: String
        if reply.status != 200 {
            raw = message.map { "HTTP \(reply.status): \($0)" } ?? "HTTP \(reply.status)"
        } else if let message {
            raw = message
        } else {
            return nil
        }
        return Redaction.sanitizeErrorDetail(raw, removing: secrets)
    }

    private static func extractedMessage(of body: Data, provider: Provider) -> String? {
        if let json = try? JSONDecoder().decode(JSONValue.self, from: body) {
            guard let object = json.objectValue else { return nil }
            let errorObject = object["error"]?.objectValue
            let candidates = [
                errorObject?["message"]?.stringValue,
                object["error"]?.stringValue,
                object["message"]?.stringValue,
                object["detail"]?.stringValue,
            ]
            if let found = candidates.compactMap({ trimmedNonEmpty($0) }).first {
                return found
            }
            if provider.descriptor.api?.reader == .xaiKey {
                let blocked = ["api_key_blocked", "api_key_disabled", "team_blocked"].filter {
                    object[$0] == .bool(true)
                }
                if !blocked.isEmpty {
                    return blocked.joined(separator: ", ")
                }
            }
            return nil
        }
        return trimmedNonEmpty(String(decoding: body, as: UTF8.self))
    }

    private static func trimmedNonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

extension ProviderHTTP.Failure {
    /// The check failure the owner sees for a request that got no reply.
    var checkFailure: HelperCheckFailure {
        switch code {
        case .timedOut: .timedOut
        case .unreachable: .unreachable
        case .invalidOverride, .unsupportedProvider, .invalidTestToken, .redirect, .bodyTooLarge, .invalidResponse: .noAnswer
        }
    }
}
