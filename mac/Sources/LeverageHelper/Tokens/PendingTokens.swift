import Foundation
import LeverageKit

/// A pasted token waits in the helper's memory for its Add request (CR-9).
actor PendingTokens: HidesToken {
    private static let arrivalLimit: Duration = .seconds(5)
    private static let lifetime = LocalHelperMessage.pastedTokenLifetime

    private let rendezvous: PendingRendezvous<ProviderToken>

    nonisolated var fieldsWithoutToken: [(String, String)] { [] }

    init(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        }
    ) {
        rendezvous = PendingRendezvous(now: now, sleep: sleep)
    }

    func insert(_ token: ProviderToken, credentialID: UUID) async {
        await rendezvous.insert(token, credentialID: credentialID, lifetime: Self.lifetime)
    }

    func take(credentialID: UUID) async -> ProviderToken? {
        await rendezvous.take(credentialID: credentialID, atMost: Self.arrivalLimit)
    }

    func discard(credentialID: UUID) async {
        await rendezvous.discard(credentialID: credentialID)
    }
}
