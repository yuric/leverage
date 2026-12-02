import Foundation
import LeverageKit
import Testing

enum OwnerAppIntegrationFixture {
    static func apiURL() throws -> URL {
        let source = try #require(ProcessInfo.processInfo.environment[EnvironmentKeys.apiURL])
        let parts = try #require(URLComponents(string: source))
        try #require(parts.scheme == "http" && parts.host == "127.0.0.1" && parts.port != nil)
        try #require(parts.user == nil && parts.password == nil && parts.path.isEmpty && parts.query == nil && parts.fragment == nil)
        return try #require(parts.url)
    }

    static func freshOwner(email: String) async throws -> OwnerClient {
        let anonymous = OwnerClient(baseURL: try apiURL(), sessionToken: nil)
        // These tests never sign into a workspace that already has an owner.
        try #require(try await anonymous.setupState().ownerExists == false)
        let request = SignInRequest(emailAddress: email, password: UUID().uuidString)
        let outcome = try await anonymous.createOwner(request, key: IdempotencyKey())
        guard case .shown(let owner)? = try outcome.completedResult() else { throw MissingOwnerSession() }
        return anonymous.signedIn(sessionToken: owner.sessionToken)
    }

    private struct MissingOwnerSession: Error {}
}
