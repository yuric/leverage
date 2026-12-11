import Foundation
import LeverageKit

/// Async FIFO permit gate with immediate cancellation and deadline wakeup.
///
/// Used with `limit > 1` (and optional adaptive scaling) to cap concurrent
/// usage reads and verify checks across large team credential lists, and with
/// `limit == 1` per provider to serialize interactive OAuth sign-ins that bind
/// local callback ports or open browser tabs.
final class ConcurrencyGate: @unchecked Sendable {
    private final class Waiter: @unchecked Sendable {
        var cancelled = false
        var settled = false
        var continuation: CheckedContinuation<Bool, Never>?
    }

    private let lock = NSLock()
    private let limit: Int
    private let adaptiveLimit: (@Sendable (Int) -> Int)?
    private var active = 0
    private var highWaterLimit: Int
    private var waiters: [Waiter] = []

    init(limit: Int, adaptiveLimit: (@Sendable (Int) -> Int)? = nil) {
        precondition(limit >= 1, "ConcurrencyGate limit must be at least 1")
        self.limit = limit
        self.adaptiveLimit = adaptiveLimit
        self.highWaterLimit = limit
    }

    /// Number of callers currently queued behind this gate (used by tests to
    /// observe queueing without timing sleeps).
    var waitingCount: Int {
        lock.withLock { waiters.count }
    }

    /// Effective concurrency cap for `inFlight` callers. When adaptive scaling
    /// is enabled, retains a sticky high-water mark while any work or waiter
    /// remains in flight so the tail of a large burst never shrinks back to the
    /// baseline cap and misses its queue deadline (resets once completely idle).
    private func effectiveLimitLocked(inFlight: Int) -> Int {
        guard let adaptiveLimit else { return limit }
        let computed = max(limit, adaptiveLimit(inFlight))
        highWaterLimit = max(highWaterLimit, computed)
        return highWaterLimit
    }

    /// Runs `body` while holding one permit, returning `nil` without running
    /// `body` when the task is cancelled or `deadline` passes before acquiring
    /// a permit.
    func withPermit<T: Sendable>(
        until deadline: ContinuousClock.Instant? = nil,
        _ body: @Sendable () async throws -> T
    ) async rethrows -> T? {
        guard await acquire(until: deadline) else { return nil }
        defer { release() }
        return try await body()
    }

    /// Acquires one permit, suspending until one is free. Returns `false` if
    /// cancelled or if `deadline` passes before acquiring.
    func acquire(until deadline: ContinuousClock.Instant? = nil) async -> Bool {
        if Task.isCancelled { return false }
        if let deadline, ContinuousClock.now >= deadline { return false }
        // Fast path: acquire immediately without creating a continuation or
        // deadline timer task when capacity is already available.
        let acquiredImmediately: Bool = lock.withLock {
            let target = effectiveLimitLocked(inFlight: active + waiters.count + 1)
            if active < target, waiters.isEmpty {
                active += 1
                return true
            }
            return false
        }
        if acquiredImmediately { return true }

        let waiter = Waiter()
        let timer: Task<Void, Never>? = deadline.map { cutoff in
            Task { [weak self] in
                try? await ContinuousClock().sleep(until: cutoff)
                self?.cancelWaiter(waiter)
            }
        }
        defer { timer?.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let result: (immediate: Bool?, extraWoken: [CheckedContinuation<Bool, Never>]) = lock.withLock {
                    if waiter.cancelled || Task.isCancelled {
                        waiter.settled = true
                        return (false, [])
                    }
                    let target = effectiveLimitLocked(inFlight: active + waiters.count + 1)
                    if active < target, waiters.isEmpty {
                        active += 1
                        waiter.settled = true
                        return (true, [])
                    }
                    waiter.continuation = continuation
                    waiters.append(waiter)
                    // If adaptive scaling increased the sticky high-water limit
                    // because of the new queue depth, wake oldest waiters up to
                    // the new cap.
                    var woken: [CheckedContinuation<Bool, Never>] = []
                    while active < target, !waiters.isEmpty {
                        let candidate = waiters.removeFirst()
                        if !candidate.settled, let next = candidate.continuation {
                            candidate.settled = true
                            candidate.continuation = nil
                            active += 1
                            woken.append(next)
                        }
                    }
                    return (nil, woken)
                }
                if let acquired = result.immediate {
                    continuation.resume(returning: acquired)
                }
                for woken in result.extraWoken {
                    woken.resume(returning: true)
                }
            }
        } onCancel: {
            self.cancelWaiter(waiter)
        }
    }

    private func cancelWaiter(_ waiter: Waiter) {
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

    /// Releases one held permit, handing it directly to the oldest waiting
    /// task if any, and resetting the sticky adaptive high-water mark once the
    /// gate drains completely idle.
    func release() {
        let next: CheckedContinuation<Bool, Never>? = lock.withLock {
            assert(active > 0, "ConcurrencyGate.release() called with no active permit")
            while !waiters.isEmpty {
                let candidate = waiters.removeFirst()
                if !candidate.settled, let continuation = candidate.continuation {
                    candidate.settled = true
                    candidate.continuation = nil
                    return continuation
                }
            }
            active = max(0, active - 1)
            if active == 0, waiters.isEmpty {
                highWaterLimit = limit
            }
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
        for provider: Provider,
        until deadline: ContinuousClock.Instant? = nil,
        _ body: @Sendable () async throws -> T
    ) async rethrows -> T? {
        let gate = gate(for: provider)
        return try await gate.withPermit(until: deadline, body)
    }

    /// Number of callers waiting for `provider`'s sign-in gate (used in tests).
    func waitingCount(for provider: Provider) -> Int {
        lock.withLock { gates[provider]?.waitingCount ?? 0 }
    }

    private func gate(for provider: Provider) -> ConcurrencyGate {
        lock.withLock {
            if let existing = gates[provider] { return existing }
            let created = ConcurrencyGate(limit: 1)
            gates[provider] = created
            return created
        }
    }
}
