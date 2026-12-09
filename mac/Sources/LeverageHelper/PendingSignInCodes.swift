import Foundation
import LeverageKit

/// A one-shot OAuth authorization code waiting in memory for the interactive
/// sign-in tool's standard input. Bytes are never logged and are zeroed once
/// consumed or discarded.
final class SignInCode: HidesToken, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8]

    nonisolated var fieldsWithoutToken: [(String, String)] { [] }

    init?(_ raw: String) {
        guard LocalHelperMessage.isValidSignInCode(raw) else { return nil }
        bytes = Array(raw.utf8)
    }

    deinit {
        zero()
    }

    /// Returns a copy of the UTF-8 bytes and immediately zeroes the stored bytes.
    func takeData() -> Data {
        lock.withLock {
            let copy = Data(bytes)
            for index in bytes.indices { bytes[index] = 0 }
            bytes.removeAll(keepingCapacity: false)
            return copy
        }
    }

    func zero() {
        lock.withLock {
            for index in bytes.indices { bytes[index] = 0 }
            bytes.removeAll(keepingCapacity: false)
        }
    }
}

/// Pasted authorization codes wait here in the helper's memory for an active
/// terminal-interactive sign-in request (`SignInWindow`).
actor PendingSignInCodes: HidesToken {
    private static let earlyArrivalLifetime: Duration = .seconds(30)

    private let rendezvous: PendingRendezvous<SignInCode>

    nonisolated var fieldsWithoutToken: [(String, String)] { [] }

    init(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        }
    ) {
        rendezvous = PendingRendezvous(now: now, sleep: sleep, onDiscard: { $0.zero() })
    }

    func insert(_ rawCode: String, credentialID: UUID) async {
        guard let code = SignInCode(rawCode) else { return }
        await rendezvous.insert(code, credentialID: credentialID, lifetime: Self.earlyArrivalLifetime)
    }

    func take(credentialID: UUID, atMost: Duration) async -> SignInCode? {
        await rendezvous.take(credentialID: credentialID, atMost: atMost)
    }

    func discard(credentialID: UUID) async {
        await rendezvous.discard(credentialID: credentialID)
    }
}
