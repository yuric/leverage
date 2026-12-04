import Foundation
import LeverageKit

/// The API tokens this app has started to add whose checks have not ended,
/// which count toward the plan's API tokens (FR-193) although the
/// credential list holds only added ones. Counting and sending Add happen
/// one token at a time, so two Add token pop-ups cannot both take the last
/// slot. The shell keeps one for every pop-up, so an Add whose pop-up was
/// closed during its check, or whose answer was lost, still holds its slot.
///
/// Only an answer about this Add itself frees a slot. The transport sends a
/// command again under the same key when the network fails, so an error
/// body may answer a later attempt, before the server looked the key up,
/// while an earlier attempt committed. The server's answers to Add:
///
/// | Answer                                  | Where the server gives it                            | Taken?  |
/// | --------------------------------------- | ---------------------------------------------------- | ------- |
/// | 200 with its result                     | the command, or its record under the key            | yes     |
/// | 409 refused                             | the command's refusal, or its record                 | no      |
/// | 422 `invalid`                           | the body's schema, or the command after finding no record of the key | no |
/// | 400 `malformed`                         | the body or the key, the same on every attempt       | no      |
/// | 202 pending                             | the command, or its record                           | unknown |
/// | 401 `unauthenticated`, `device_session_expired` | the session, before the key is looked up     | unknown |
/// | 403, 404, 422 `key_reused`, 422 other   | before the key is looked up, or not about this body  | unknown |
/// | 423 `workspace_locked`                  | the workspace's access, before the key is looked up  | unknown |
/// | 429, 503 `service_unavailable`, any 5xx | throttling, the release permit, or a failure         | unknown |
/// | a body or status the app cannot read    |                                                      | unknown |
/// | no answer (lost, timed out)             |                                                      | unknown |
///
/// So every outcome of one Add:
///
/// | Add                             | What the app reads          | Slot                     |
/// | ------------------------------- | --------------------------- | ------------------------ |
/// | not sent (cancelled, no helper) | nothing                     | freed                    |
/// | sent                            | taken                       | held by its check        |
/// | sent                            | not taken                   | freed                    |
/// | sent                            | unknown                     | held under its key       |
///
/// The next count settles a key it holds. While the helper still keeps the
/// pasted token (`LocalHelperMessage.pastedTokenLifetime`, from when the
/// app reserved the slot, which is before it handed the token over), it
/// sends the same Add again under that key. The server takes the workspace
/// lock first, so a first attempt still in its transaction has committed or
/// rolled back by then; a key it holds is answered from its record and runs
/// nothing, and no key adds a second credential with the same id. So the
/// answer is the first attempt's, or, when that never ran, this one's own,
/// read by the table above. Once the helper has let the token go, a new Add
/// could only start a check that fails, so the count reads the key's record
/// (`get_owner_command`) instead:
///
/// | Record of the key               | Slot                                  |
/// | ------------------------------- | ------------------------------------- |
/// | completed with its check        | held by its check, which is read next |
/// | refused                         | freed                                 |
/// | none (404)                      | freed: never taken, and the token gone |
/// | pending                         | held under its key                    |
/// | another error, or no answer     | held under its key                    |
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
        /// When the slot was last reserved, before the token went to the
        /// helper.
        var reservedAt: ContinuousClock.Instant?
        /// The Adds sent whose answers did not settle whether the server took
        /// them, each with its key.
        var unsettled: [Unsettled] = []
        /// The check the server started once it took Add.
        var check: UUID?
    }

    private struct Unsettled: Equatable {
        let request: AddCredentialRequest
        let key: IdempotencyKey
        /// When the token this Add checks went to the helper, at the latest.
        let tokenSentBy: ContinuousClock.Instant
    }

    private var started: [UUID: Started] = [:]
    private var isCounting = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private let now: @MainActor () -> ContinuousClock.Instant

    init(now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
    }

    /// Whether the failure of an Add says the server did not take it, by the
    /// first table above: a refusal, or an `invalid` or `malformed` error
    /// body. Every other failure leaves it unknown.
    nonisolated static func notTaken(by error: any Error) -> Bool {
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
    func reserve(_ credentialID: UUID) {
        var add = started[credentialID] ?? Started()
        add.sending = true
        add.reservedAt = now()
        started[credentialID] = add
    }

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
        add.unsettled.removeAll { $0.key == key }
        add.unsettled.append(Unsettled(request: request, key: key, tokenSentBy: add.reservedAt ?? now()))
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
    ///
    /// `isCurrent` says whether the session the count runs in is still the
    /// app's. It is asked right before each Add is sent again: once the
    /// session ended, no Add is sent, and each Add left unsettled holds its
    /// slot.
    func unfinished(
        excluding own: UUID, api: any OwnerAPI, isCurrent: @escaping @MainActor @Sendable () -> Bool = { true }
    ) async -> Set<UUID> {
        var holding: Set<UUID> = []
        for credentialID in started.keys.sorted(by: { $0.uuidString < $1.uuidString }) where credentialID != own {
            if await holdsSlot(credentialID, api: api, isCurrent: isCurrent) { holding.insert(credentialID) }
        }
        return holding
    }

    private func holdsSlot(_ credentialID: UUID, api: any OwnerAPI, isCurrent: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        guard let add = started[credentialID] else { return false }
        if add.sending { return true }
        if add.check == nil {
            switch await settle(add.unsettled, api: api, isCurrent: isCurrent) {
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

    /// Settles each unsettled Add, by sending it again or by reading its
    /// record. Every Add of one credential carries its id, so at most one of
    /// them is taken.
    private func settle(_ sent: [Unsettled], api: any OwnerAPI, isCurrent: @escaping @MainActor @Sendable () -> Bool) async -> Settled {
        var answer = Settled.notTaken
        for add in sent {
            let settled: Settled
            if now() - add.tokenSentBy >= LocalHelperMessage.pastedTokenLifetime {
                settled = await readRecord(add, api: api)
            } else if isCurrent() {
                // Bound to the session for each of the transport's attempts.
                settled = await HTTPTransport.$mayStillSend.withValue({ await isCurrent() }) {
                    await sendAgain(add, api: api)
                }
            } else {
                // The session ended: nothing is sent, and the Add stays unsettled.
                settled = .unknown
            }
            switch settled {
            case .taken: return settled
            case .notTaken: continue
            case .unknown: answer = .unknown
            }
        }
        return answer
    }

    private func sendAgain(_ add: Unsettled, api: any OwnerAPI) async -> Settled {
        do {
            let outcome = try await api.addCredential(add.request, key: add.key)
            guard let result = try outcome.completedResult() else { return .unknown }
            return .taken(result.helperRequestID)
        } catch {
            return Self.notTaken(by: error) ? .notTaken : .unknown
        }
    }

    private func readRecord(_ add: Unsettled, api: any OwnerAPI) async -> Settled {
        do {
            let outcome = try await api.command(key: add.key)
            switch outcome.outcome {
            case .completed: return outcome.helperRequestID.map(Settled.taken) ?? .unknown
            case .refused: return .notTaken
            case .pending: return .unknown
            }
        } catch let error as TransportError where error.code == .notFound {
            return .notTaken
        } catch {
            return .unknown
        }
    }

    private func store(_ add: Started, for credentialID: UUID) {
        started[credentialID] = add.sending || !add.unsettled.isEmpty || add.check != nil ? add : nil
    }
}
