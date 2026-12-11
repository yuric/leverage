import Foundation
import LeverageKit

/// Async FIFO permit gate with immediate cancellation wakeup.
///
/// Used with `limit > 1` to cap concurrent usage reads across large team
/// credential lists, and with `limit == 1` per provider to serialize
/// interactive OAuth sign-ins that bind local callback ports or open browser
/// tabs.
final class ConcurrencyGate: @unchecked Sendable {
    private final class Waiter: @unchecked Sendable {
        var cancelled = false
        var settled = false
        var continuation: CheckedContinuation<Bool, Never>?
    }

    private let lock = NSLock()
    private let limit: Int
    private var active = 0
    private var waiters: [Waiter] = []

    init(limit: Int) {
        precondition(limit >= 1, "ConcurrencyGate limit must be at least 1")
        self.limit = limit
    }

    /// Runs `body` while holding one permit, returning `nil` without running
    /// `body` when the task is cancelled before acquiring a permit.
    func withPermit<T: Sendable>(
        _ body: @Sendable () async throws -> T
    ) async rethrows -> T? {
        guard await acquire() else { return nil }
        defer { release() }
        return try await body()
    }

    /// Acquires one permit, suspending until one is free. Returns `false` if
    /// cancelled before acquiring.
    func acquire() async -> Bool {
        if Task.isCancelled { return false }
        let waiter = Waiter()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: Bool? = lock.withLock {
                    if waiter.cancelled || Task.isCancelled {
                        waiter.settled = true
                        return false
                    }
                    if active < limit {
                        active += 1
                        waiter.settled = true
                        return true
                    }
                    waiter.continuation = continuation
                    waiters.append(waiter)
                    return nil
                }
                if let acquired = immediate {
                    continuation.resume(returning: acquired)
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Bool, Never>? = lock.withLock {
                waiter.cancelled = true
                guard !waiter.settled,
                      let index = waiters.firstIndex(where: { $0 === waiter }) else {
                    return nil
                }
                waiters.remove(at: index)
                waiter.settled = true
                let continuation = waiter.continuation
                waiter.continuation = nil
                return continuation
            }
            cancelled?.resume(returning: false)
        }
    }

    /// Releases one held permit, handing it directly to the oldest waiting
    /// task if any.
    func release() {
        let next: CheckedContinuation<Bool, Never>? = lock.withLock {
            while !waiters.isEmpty {
                let candidate = waiters.removeFirst()
                if !candidate.settled, let continuation = candidate.continuation {
                    candidate.settled = true
                    candidate.continuation = nil
                    return continuation
                }
            }
            active = max(0, active - 1)
            return nil
        }
        next?.resume(returning: true)
    }
}

/// Serializes interactive sign-in flows per provider so concurrent logins for
/// the same provider never collide on localhost OAuth callback ports or race
/// over browser tabs, while different providers still run concurrently.
final class ProviderSignInGate: @unchecked Sendable {
    private let lock = NSLock()
    private var gates: [Provider: ConcurrencyGate] = [:]

    func withLock<T: Sendable>(
        for provider: Provider, _ body: @Sendable () async throws -> T
    ) async rethrows -> T? {
        let gate = lock.withLock {
            if let existing = gates[provider] { return existing }
            let created = ConcurrencyGate(limit: 1)
            gates[provider] = created
            return created
        }
        return try await gate.withPermit(body)
    }
}
