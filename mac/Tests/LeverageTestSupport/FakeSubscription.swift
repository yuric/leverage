import Foundation
import LeverageKit

/// A `SubscriptionStoring` in memory, for tests. A test can start it at a
/// state, make saving fail, and read what was saved, in order.
public final class FakeSubscriptionStore: SubscriptionStoring, @unchecked Sendable {
    public let stored: Locked<SubscriptionState>
    /// Every state `save` was given, in order, failures included.
    public let saves = Locked<[SubscriptionState]>([])
    /// When set, `save` throws it and keeps nothing.
    public let failure = Locked<(any Error)?>(nil)

    public init(stored: SubscriptionState = .none) {
        self.stored = Locked(stored)
    }

    public func load() -> SubscriptionState { stored.value }

    public func save(_ state: SubscriptionState) throws {
        saves.update { $0.append(state) }
        if let error = failure.value { throw error }
        stored.value = state
    }
}

/// A `SubscriptionServiceClient` that answers what the test sets, or throws
/// it, and counts the reads.
public final class FakeSubscriptionService: SubscriptionServiceClient, @unchecked Sendable {
    public let answer = Locked<Result<SubscriptionState, any Error>>(.success(.none))
    public let reads = Locked(0)

    public init() {}

    public func subscription() async throws -> SubscriptionState {
        reads.update { $0 += 1 }
        return try answer.value.get()
    }
}
