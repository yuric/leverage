import Foundation
import LeverageKit

/// The API tokens this app has started to add whose checks have not ended,
/// which count toward the plan's API tokens (FR-193) although the
/// credential list holds only added ones. Counting and sending Add happen
/// one token at a time, so two Add token pop-ups cannot both take the last
/// slot. The shell keeps one for every pop-up, so an Add whose pop-up was
/// closed during its check still holds its slot until that check ends.
@MainActor
final class UnfinishedTokenAdds {
    /// Each started Add by credential id, with its check once the server
    /// answered Add; nil while Add is on its way.
    private var started: [UUID: UUID?] = [:]
    private var isCounting = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init() {}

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
    func reserve(_ credentialID: UUID) { started[credentialID] = .some(nil) }

    /// The server took Add: the slot is held while `check` runs.
    func checking(_ credentialID: UUID, check: UUID) { started[credentialID] = .some(check) }

    /// The Add was not taken, or its check ended: the slot is free.
    func release(_ credentialID: UUID) { started[credentialID] = nil }

    /// How many started Adds, other than `excluding`, are still being
    /// checked. An Add on its way counts. A check that has ended frees its
    /// slot; one whose state cannot be read counts for nothing, as every
    /// plan count that cannot be read does.
    func unfinished(excluding: Set<UUID>, api: any OwnerAPI) async -> Int {
        var count = 0
        for (credentialID, check) in started where !excluding.contains(credentialID) {
            guard let check else {
                count += 1
                continue
            }
            guard let status = try? await api.helperRequest(id: check, wait: nil, changedAfter: nil) else { continue }
            switch status.request.state {
            case .finished, .failed:
                if started[credentialID] == .some(check) { started[credentialID] = nil }
            case .queued, .pickedUp:
                count += 1
            }
        }
        return count
    }
}
