import Foundation

/// What one helper knows of each task across the hosted requests it runs at
/// once (FR-173, FR-180, FR-187). The requests that change what the hosting
/// service holds for a task, or the task's snapshots, take turns: a
/// snapshot from its copy to the server's record and the removal of the
/// others, a deploy from its push grant to Start action, and a removal from
/// its first call to its clean-up. An action whose app a removal found gone
/// gets no push grant again, so no place is reserved after its teardown.
actor HostedTasks {
    private var busy: Set<UUID> = []
    private var waiting: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var removed: Set<UUID> = []

    /// Returns once it is the task's turn.
    func begin(_ task: UUID) async {
        guard busy.contains(task) else {
            busy.insert(task)
            return
        }
        await withCheckedContinuation { waiting[task, default: []].append($0) }
    }

    /// Ends the turn `begin` gave, handing it to the next in line.
    func end(_ task: UUID) {
        guard var queue = waiting[task], !queue.isEmpty else {
            busy.remove(task)
            return
        }
        let next = queue.removeFirst()
        waiting[task] = queue.isEmpty ? nil : queue
        next.resume()
    }

    func appRemoved(action: UUID) { removed.insert(action) }

    func wasRemoved(action: UUID) -> Bool { removed.contains(action) }

    /// Clean-ups begun and not yet done, kept here too in case their note
    /// on disk could not be written.
    private var cleanUps: Set<UUID> = []

    func cleanUpPending(_ task: UUID) { cleanUps.insert(task) }

    func cleanUpDone(_ task: UUID) { cleanUps.remove(task) }

    func pendingCleanUps() -> Set<UUID> { cleanUps }
}
