import Foundation
import LeverageKit

/// The API tokens this app has started to add whose checks have not ended,
/// which count toward the plan's API tokens (FR-193) although the
/// credential list holds only added ones. Counting and sending Add happen
/// one token at a time, so two Add token pop-ups cannot both take the last
/// slot. The shell keeps one for every pop-up, so an Add whose pop-up was
/// closed during its check, or whose answer was lost, still holds its slot
/// until its check ends or the server's record shows it was not taken.
@MainActor
final class UnfinishedTokenAdds {
    /// One started Add, by credential id.
    private struct Started: Equatable {
        /// Add is on its way: it holds its slot whatever the server says.
        var sending = false
        /// The keys of Adds sent whose answers were lost: the server may have
        /// taken one, which `get_owner_command` tells.
        var unanswered: [IdempotencyKey] = []
        /// The check the server started once it took Add.
        var check: UUID?
    }

    private var started: [UUID: Started] = [:]
    private var isCounting = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init() {}

    /// How many presses wait for the count in progress.
    var queued: Int { waiting.count }

    /// Runs `body`, a count and what follows it, with no other token's count
    /// in between.
    func oneAtATime<T>(_ body: () async -> T) async -> T {
        while isCounting { await withCheckedContinuation { waiting.append($0) } }
        isCounting = true
        defer {
            isCounting = false
            if !waiting.isEmpty { waiting.removeFirst().resume() }
        }
        return await body()
    }

    /// An Add about to be sent holds its slot from now on.
    func reserve(_ credentialID: UUID) { started[credentialID, default: Started()].sending = true }

    /// The Add was not sent, or the server answered it without taking it:
    /// its slot is free, unless an earlier Add of it may have been taken.
    func notTaken(_ credentialID: UUID) {
        guard var add = started[credentialID] else { return }
        add.sending = false
        store(add, for: credentialID)
    }

    /// The Add sent under `key` got no answer: whether the server took it is
    /// read from its record when the next count needs it.
    func unanswered(_ credentialID: UUID, key: IdempotencyKey) {
        var add = started[credentialID] ?? Started()
        add.sending = false
        if !add.unanswered.contains(key) { add.unanswered.append(key) }
        store(add, for: credentialID)
    }

    /// The server took Add: the slot is held while `check` runs.
    func checking(_ credentialID: UUID, check: UUID) { started[credentialID] = Started(check: check) }

    /// Its check ended: added, the token is in the credential list; failed,
    /// its slot is free.
    func release(_ credentialID: UUID) { started[credentialID] = nil }

    /// The credential ids of the started Adds, other than `own`, that still
    /// hold a slot. An Add on its way holds one. An Add whose answer was lost
    /// holds one while the server's record of its key says it is pending or
    /// took it with a check still running; a key the server has no record of,
    /// or refused, frees it. A check that has ended frees its slot. A state
    /// that cannot be read counts for nothing, as every plan count that
    /// cannot be read does.
    ///
    /// Read before the credential list: a check that passes in between has
    /// put its token in the list by then, in the same transition.
    func unfinished(excluding own: UUID, api: any OwnerAPI) async -> Set<UUID> {
        var holding: Set<UUID> = []
        for credentialID in started.keys.sorted(by: { $0.uuidString < $1.uuidString }) where credentialID != own {
            if await holdsSlot(credentialID, api: api) { holding.insert(credentialID) }
        }
        return holding
    }

    private func holdsSlot(_ credentialID: UUID, api: any OwnerAPI) async -> Bool {
        guard let add = started[credentialID] else { return false }
        if add.sending { return true }
        if add.check == nil {
            switch await recorded(add.unanswered, api: api) {
            case .taken(let check):
                guard started[credentialID] == add else { return started[credentialID] != nil }
                started[credentialID] = Started(check: check)
            case .pending:
                return true
            case .notTaken:
                if started[credentialID] == add { started[credentialID] = nil }
                return started[credentialID] != nil
            case .unreadable:
                return false
            }
        }
        guard let check = started[credentialID]?.check else { return started[credentialID] != nil }
        guard let status = try? await api.helperRequest(id: check, wait: nil, changedAfter: nil) else { return false }
        switch status.request.state {
        case .finished, .failed:
            if started[credentialID]?.check == check { started[credentialID] = nil }
            return started[credentialID] != nil
        case .queued, .pickedUp:
            return true
        }
    }

    private enum Record { case taken(UUID), pending, notTaken, unreadable }

    /// What the server recorded under the keys of Adds whose answers were
    /// lost. Every Add of one credential carries its id, so at most one of
    /// them is taken.
    private func recorded(_ keys: [IdempotencyKey], api: any OwnerAPI) async -> Record {
        var answer = Record.notTaken
        for key in keys {
            do {
                let outcome = try await api.command(key: key)
                switch outcome.outcome {
                case .completed:
                    guard let check = outcome.helperRequestID else { return .unreadable }
                    return .taken(check)
                case .pending: answer = .pending
                case .refused: continue
                }
            } catch let error as TransportError where error.code == .notFound {
                continue
            } catch {
                if case .notTaken = answer { answer = .unreadable }
            }
        }
        return answer
    }

    private func store(_ add: Started, for credentialID: UUID) {
        started[credentialID] = add.sending || !add.unanswered.isEmpty || add.check != nil ? add : nil
    }
}
