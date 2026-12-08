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
        guard !raw.isEmpty, !raw.contains("\n"), !raw.contains("\r") else { return nil }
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

    private enum Payload: Sendable {
        case code(SignInCode)
        case waiter(CheckedContinuation<SignInCode?, Never>)

        func clear() {
            switch self {
            case .code(let code):
                code.zero()
            case .waiter(let continuation):
                continuation.resume(returning: nil)
            }
        }
    }

    private struct Slot: Sendable {
        let id: UUID
        let deadline: ContinuousClock.Instant
        let payload: Payload
        let timer: Task<Void, Never>

        func finish(returning code: SignInCode? = nil) {
            timer.cancel()
            switch payload {
            case .code(let stored):
                if code == nil { stored.zero() }
            case .waiter(let continuation):
                continuation.resume(returning: code)
            }
        }
    }

    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (ContinuousClock.Instant) async throws -> Void
    private var slots: [UUID: Slot] = [:]

    nonisolated var fieldsWithoutToken: [(String, String)] { [] }

    init(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        }
    ) {
        self.now = now
        self.sleep = sleep
    }

    deinit {
        for slot in slots.values { slot.finish() }
    }

    func insert(_ rawCode: String, credentialID: UUID) {
        guard let code = SignInCode(rawCode) else { return }
        let receivedAt = now()
        if let slot = slots.removeValue(forKey: credentialID) {
            if case .waiter = slot.payload, receivedAt < slot.deadline {
                slot.finish(returning: code)
                return
            }
            slot.finish()
        }
        schedule(.code(code), credentialID: credentialID, id: UUID(),
                 deadline: receivedAt + Self.earlyArrivalLifetime)
    }

    func take(credentialID: UUID, atMost: Duration) async -> SignInCode? {
        guard atMost > .zero else { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            let code: SignInCode? = await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                let startedAt = now()
                if let slot = slots[credentialID] {
                    guard case .code(let buffered) = slot.payload else {
                        continuation.resume(returning: nil)
                        return
                    }
                    _ = slots.removeValue(forKey: credentialID)
                    slot.timer.cancel()
                    if startedAt < slot.deadline {
                        continuation.resume(returning: buffered)
                        return
                    }
                    buffered.zero()
                }
                schedule(.waiter(continuation), credentialID: credentialID, id: waiterID,
                         deadline: startedAt + atMost)
            }
            if Task.isCancelled {
                code?.zero()
                return nil
            }
            return code
        } onCancel: {
            Task { await self.discard(credentialID: credentialID, ifCurrent: waiterID) }
        }
    }

    func discard(credentialID: UUID) {
        slots.removeValue(forKey: credentialID)?.finish()
    }

    private func schedule(_ payload: Payload, credentialID: UUID, id: UUID, deadline: ContinuousClock.Instant) {
        let timer = Task.detached { [weak self, sleep] in
            do {
                try await sleep(deadline)
                try Task.checkCancellation()
            } catch {
                return
            }
            await self?.discard(credentialID: credentialID, ifCurrent: id)
        }
        slots[credentialID] = Slot(id: id, deadline: deadline, payload: payload, timer: timer)
    }

    private func discard(credentialID: UUID, ifCurrent id: UUID) {
        guard slots[credentialID]?.id == id else { return }
        discard(credentialID: credentialID)
    }
}
