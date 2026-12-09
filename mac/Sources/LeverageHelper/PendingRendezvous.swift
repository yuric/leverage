import Foundation
import LeverageKit

/// One-shot timed rendezvous keyed by credential ID, shared by `PendingTokens`
/// and `PendingSignInCodes` so both use the same slot, deadline, cancellation,
/// and cleanup semantics.
actor PendingRendezvous<Value: Sendable>: HidesToken {
    private enum Payload: Sendable {
        case value(Value)
        case waiter(CheckedContinuation<Value?, Never>)
    }

    private struct Slot: Sendable {
        let id: UUID
        let deadline: ContinuousClock.Instant
        let payload: Payload
        let timer: Task<Void, Never>

        func finish(returning value: Value? = nil, onDiscard: @Sendable (Value) -> Void) {
            timer.cancel()
            switch payload {
            case .value(let stored):
                if value == nil { onDiscard(stored) }
            case .waiter(let continuation):
                continuation.resume(returning: value)
            }
        }
    }

    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (ContinuousClock.Instant) async throws -> Void
    private let onDiscard: @Sendable (Value) -> Void
    private var slots: [UUID: Slot] = [:]

    nonisolated var fieldsWithoutToken: [(String, String)] { [] }

    init(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        },
        onDiscard: @escaping @Sendable (Value) -> Void = { _ in }
    ) {
        self.now = now
        self.sleep = sleep
        self.onDiscard = onDiscard
    }

    deinit {
        for slot in slots.values { slot.finish(onDiscard: onDiscard) }
    }

    func insert(_ value: Value, credentialID: UUID, lifetime: Duration) {
        let receivedAt = now()
        if let slot = slots.removeValue(forKey: credentialID) {
            if case .waiter = slot.payload, receivedAt < slot.deadline {
                slot.finish(returning: value, onDiscard: onDiscard)
                return
            }
            slot.finish(onDiscard: onDiscard)
        }
        schedule(.value(value), credentialID: credentialID, id: UUID(), deadline: receivedAt + lifetime)
    }

    func take(credentialID: UUID, atMost: Duration) async -> Value? {
        guard atMost > .zero else { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            let received: Value? = await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                let startedAt = now()
                if let slot = slots[credentialID] {
                    guard case .value(let buffered) = slot.payload else {
                        continuation.resume(returning: nil)
                        return
                    }
                    _ = slots.removeValue(forKey: credentialID)
                    slot.timer.cancel()
                    if startedAt < slot.deadline {
                        continuation.resume(returning: buffered)
                        return
                    }
                    onDiscard(buffered)
                }
                schedule(.waiter(continuation), credentialID: credentialID, id: waiterID,
                         deadline: startedAt + atMost)
            }
            if Task.isCancelled {
                if let received { onDiscard(received) }
                return nil
            }
            return received
        } onCancel: {
            Task { await self.discard(credentialID: credentialID, ifCurrent: waiterID) }
        }
    }

    func discard(credentialID: UUID) {
        slots.removeValue(forKey: credentialID)?.finish(onDiscard: onDiscard)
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
