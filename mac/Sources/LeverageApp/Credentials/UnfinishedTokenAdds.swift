import Foundation
import LeverageKit

/// The API tokens this app has started to add whose checks have not ended,
/// which count toward the plan's API tokens (FR-193) although the
/// credential list holds only added ones. Counting and sending Add happen
/// one token at a time, so two Add token pop-ups cannot both take the last
/// slot. The shell keeps one for every pop-up, so an Add whose pop-up was
/// closed during its check, or whose answer was lost, still holds its slot.
///
/// Only a definitive answer frees a slot. Every outcome of one Add:
///
/// | Add                              | What the app reads               | Taken?  | Slot                     |
/// | -------------------------------- | -------------------------------- | ------- | ------------------------ |
/// | not sent (cancelled, no helper)  | nothing                          | no      | freed                    |
/// | sent                             | 200 with its result              | yes     | held by its check        |
/// | sent                             | 409 refused                      | no      | freed                    |
/// | sent                             | an error body (400 to 423)       | no      | freed: rolled back       |
/// | sent                             | 202 pending                      | unknown | held under its key       |
/// | sent                             | a body or status it cannot read  | unknown | held under its key       |
/// | sent                             | no answer (lost, timed out)      | unknown | held under its key       |
///
/// The next count settles a key it holds by sending the same Add again
/// under that key. The server takes the workspace lock first, so a first
/// call still in flight has committed or rolled back by then; a key it
/// holds is answered from its record and runs nothing, and no key adds a
/// second credential with the same id. So the answer is the first call's,
/// or, when that never ran, this call's own:
///
/// | Same Add sent again              | Slot                                        |
/// | -------------------------------- | ------------------------------------------- |
/// | 200 with its result              | held by its check, which is read next       |
/// | 409 refused                      | freed                                       |
/// | 422 invalid or malformed         | freed: it ran, or would, and rolled back    |
/// | 202 pending                      | held under its key                          |
/// | another error body (401, 423 …)  | held under its key: it never reached a look |
/// | a body it cannot read, no answer | held under its key                          |
///
/// A check read queued or picked up holds the slot; finished or failed
/// frees it, since a passed token is then in the credential list; a check
/// that cannot be read holds it.
@MainActor
final class UnfinishedTokenAdds {
    /// One started Add, by credential id.
    private struct Started: Equatable {
        /// Add is on its way: it holds its slot whatever the server says.
        var sending = false
        /// The Adds sent whose answers did not settle whether the server took
        /// them, each with its key.
        var unsettled: [Unsettled] = []
        /// The check the server started once it took Add.
        var check: UUID?
    }

    private struct Unsettled: Equatable {
        let request: AddCredentialRequest
        let key: IdempotencyKey
    }

    private var started: [UUID: Started] = [:]
    private var isCounting = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init() {}

    /// Whether the failure of an Add that was sent says the server did not
    /// take it: a refusal, or an error body, which the server answers only
    /// after rolling the command back. Anything else leaves it unknown.
    nonisolated static func refusedTaking(_ error: any Error) -> Bool {
        switch error {
        case LeverageClientError.refused: true
        case is TransportError: true
        default: false
        }
    }

    /// Whether the failure of the same Add sent again says the first was not
    /// taken: a refusal, or an `invalid` or `malformed` error body, which
    /// comes from checking the request after the server found no record of
    /// its key, or from its body, which the first call shared.
    nonisolated static func settlesNotTaken(_ error: any Error) -> Bool {
        switch error {
        case LeverageClientError.refused: true
        case let error as TransportError: error.code == .invalid || error.code == .malformed
        default: false
        }
    }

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

    /// The Add was not sent, or the server answered that it did not take
    /// it: its slot is free, unless an earlier Add of it is unsettled.
    func notTaken(_ credentialID: UUID) {
        guard var add = started[credentialID] else { return }
        add.sending = false
        store(add, for: credentialID)
    }

    /// The Add sent under `key` got an answer that does not say whether the
    /// server took it: its slot is held until a count settles it.
    func unsettled(_ request: AddCredentialRequest, key: IdempotencyKey) {
        var add = started[request.credentialID] ?? Started()
        add.sending = false
        let sent = Unsettled(request: request, key: key)
        if !add.unsettled.contains(sent) { add.unsettled.append(sent) }
        store(add, for: request.credentialID)
    }

    /// The server took Add: the slot is held while `check` runs.
    func checking(_ credentialID: UUID, check: UUID) { started[credentialID] = Started(check: check) }

    /// Its check ended: added, the token is in the credential list; failed,
    /// its slot is free.
    func release(_ credentialID: UUID) { started[credentialID] = nil }

    /// The credential ids of the started Adds, other than `own`, that still
    /// hold a slot, as the tables above say.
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
            switch await settle(add.unsettled, api: api) {
            case .taken(let check):
                guard started[credentialID] == add else { return started[credentialID] != nil }
                started[credentialID] = Started(check: check)
            case .notTaken:
                if started[credentialID] == add { started[credentialID] = nil }
                return started[credentialID] != nil
            case .unknown:
                return true
            }
        }
        guard let check = started[credentialID]?.check else { return started[credentialID] != nil }
        guard let status = try? await api.helperRequest(id: check, wait: nil, changedAfter: nil) else { return true }
        switch status.request.state {
        case .finished, .failed:
            if started[credentialID]?.check == check { started[credentialID] = nil }
            return started[credentialID] != nil
        case .queued, .pickedUp:
            return true
        }
    }

    private enum Settled { case taken(UUID), notTaken, unknown }

    /// Sends each unsettled Add again under its key. Every Add of one
    /// credential carries its id, so at most one of them is taken.
    private func settle(_ sent: [Unsettled], api: any OwnerAPI) async -> Settled {
        var answer = Settled.notTaken
        for add in sent {
            do {
                let outcome = try await api.addCredential(add.request, key: add.key)
                guard let result = try outcome.completedResult() else {
                    answer = .unknown
                    continue
                }
                return .taken(result.helperRequestID)
            } catch where Self.settlesNotTaken(error) {
                continue
            } catch {
                answer = .unknown
            }
        }
        return answer
    }

    private func store(_ add: Started, for credentialID: UUID) {
        started[credentialID] = add.sending || !add.unsettled.isEmpty || add.check != nil ? add : nil
    }
}
