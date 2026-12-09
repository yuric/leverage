import Foundation
import LeverageKit

/// How the request loop ended.
enum LoopEnd: Equatable, Sendable {
    /// The helper's token was ended: `401` (PK-4).
    case unauthorized
    /// The helper is stopping.
    case cancelled
}

/// `GET /v1/helper/next` as a long poll, one task per request, so a long
/// wait in one (an add waiting for the owner's sign-in) never blocks
/// another (a Start), and each request's result reported with a key of its
/// own (IN-23). It never pauses more than 2 seconds between calls, also
/// after an error (CL-31), and ends on `401`.
struct RequestLoop: Sendable {
    /// Does one request; nil reports nothing (the helper is stopping).
    typealias Handle = @Sendable (HelperRequest) async -> HelperRequestResult?

    let api: any HelperAPI
    let timings: HelperTimings
    let log: Log
    let handle: Handle
    let running: RunningRequests
    /// A finished Add is handed back only when its report never started or
    /// the server definitively refused it. The callback can erase its secret.
    let onUnaccepted: Unaccepted
    /// The results kept to be sent when polling answers again (`isKept`).
    let kept = KeptResults()

    typealias Unaccepted = @Sendable (HelperRequest, HelperRequestResult) async -> Void

    /// Optional seam invoked after a request task starts and before `work`
    /// attaches, for testing pre-attach request cancellation races.
    var beforeAttachWork: (@Sendable (UUID) async -> Void)? = nil

    init(
        api: any HelperAPI, timings: HelperTimings, log: Log, running: RunningRequests = RunningRequests(),
        onUnaccepted: @escaping Unaccepted = { _, _ in }, handle: @escaping Handle
    ) {
        self.api = api
        self.timings = timings
        self.log = log
        self.handle = handle
        self.running = running
        self.onUnaccepted = onUnaccepted
    }

    /// Runs until `401` or until the calling task is cancelled; the
    /// requests still running are cancelled then too.
    func run() async -> LoopEnd {
        let end = await poll()
        await running.cancelAll()
        return end
    }

    private func poll() async -> LoopEnd {
        while !Task.isCancelled {
            let next: HelperNext
            do {
                next = try await api.next(wait: timings.longPollSeconds)
            } catch {
                if Self.isUnauthorized(error) {
                    log.error("the helper's token was not accepted; stopping")
                    return .unauthorized
                }
                if Task.isCancelled { break }
                log.warning("could not ask for the next request; asking again")
                try? await Task.sleep(for: timings.pauseAfterError)
                continue
            }
            // The server answers again: what could not be sent goes now.
            resendKept()
            guard let request = next.request else { continue }
            running.start(request) {
                guard !Task.isCancelled else { return }
                if running.takePendingCancel(request.id) || running.wasCancelledByRequest(request.id) {
                    log.info("cancelled queued \(request.kind.rawValue) request \(request.id.contractString)")
                    if let cancelled = Self.cancelledResult(for: request) {
                        await deliver(KeptResults.Entry(request: request, result: cancelled, key: IdempotencyKey()))
                    }
                    return
                }
                log.info("doing \(request.kind.rawValue) request \(request.id.contractString)")
                let work = Task { [handle] in await handle(request) }
                await beforeAttachWork?(request.id)
                running.attachWork(work, for: request.id)
                let result = await work.value
                if Task.isCancelled {
                    if let result { await onUnaccepted(request, result) }
                    return
                }
                if running.wasCancelledByRequest(request.id) {
                    if let result, result.outcome == .finished {
                        await onUnaccepted(request, result)
                    }
                    if let report = (result?.outcome == .failed ? result : nil) ?? Self.cancelledResult(for: request) {
                        await deliver(KeptResults.Entry(request: request, result: report, key: IdempotencyKey()))
                    }
                    return
                }
                guard let result else { return }
                await deliver(KeptResults.Entry(request: request, result: result, key: IdempotencyKey()))
            }
        }
        return .cancelled
    }

    /// Whether a result of this kind is kept once its sends are used up,
    /// to be sent when polling answers again. The change a Share or a
    /// removal made on the hosting service stands whether or not the
    /// server heard of it, and the server waits for the helper's word on a
    /// change it knows the helper took up (FR-187): thrown away, the card
    /// would wait until a new helper token.
    static func isKept(_ kind: HelperRequestKind) -> Bool { kind == .setShare || kind == .removeApp }

    static func cancelledResult(for request: HelperRequest) -> HelperRequestResult? {
        switch request.kind {
        case .snapshotWork, .buildImage, .deployApp:
            return nil
        default:
            return HelperRequestResult(outcome: .failed, checks: [], toolVersion: nil)
        }
    }

    private func deliver(_ entry: KeptResults.Entry) async {
        guard !Task.isCancelled else {
            // No send has started for a newly finished Add.
            await onUnaccepted(entry.request, entry.result)
            return
        }
        switch await report(entry) {
        case .taken:
            return
        case .unconfirmed where entry.finishedAdd:
            log.warning("kept the local credential: the Add result could not be confirmed")
        case .unconfirmed where Self.isKept(entry.request.kind) && !Task.isCancelled:
            log.warning("the result of request \(entry.request.id.contractString) is kept to be sent again")
            kept.put(entry)
        case .unconfirmed, .refused:
            await onUnaccepted(entry.request, entry.result)
        }
    }

    /// Sends each kept result again, under the key it was first sent with.
    /// One whose request is still being worked stays kept for the next
    /// poll (`RunningRequests.start` runs nothing for it).
    private func resendKept() {
        for waiting in kept.all {
            running.start(waiting.request) {
                guard let entry = kept.take(waiting.request.id) else { return }
                await deliver(entry)
            }
        }
    }

    /// How many times one result is sent before the helper gives up on it,
    /// or keeps it for when polling answers again (`isKept`).
    static let reportAttempts = 30

    /// How a result's sends ended.
    private enum Sent { case taken, refused, unconfirmed }

    /// Sends a request's result under one key, again with the same key
    /// after every answer that is not final (`isFinal`: a lost result
    /// would leave the request picked up and unfinished), pausing at most
    /// 2 seconds between sends (CL-31), until it is taken, finally
    /// refused, the helper stops, or `reportAttempts` sends have failed.
    /// A send the network failed may still have reached the server, so
    /// an unconfirmed send leaves open whether the server took it.
    private func report(_ entry: KeptResults.Entry) async -> Sent {
        var pause = timings.pauseAfterError
        var earlierSendUnconfirmed = false
        for attempt in 1...Self.reportAttempts {
            let refusal: any Error
            do {
                // A 409 the transport decoded is returned, not thrown.
                let outcome = try await api.reportRequestResult(requestID: entry.request.id, entry.result, key: entry.key)
                _ = try outcome.completedResult()
                return .taken
            } catch {
                refusal = error
            }
            if Self.isFinal(refusal) {
                // A later refusal (for example, an expired helper token) says
                // nothing about a previous send whose reply was lost.
                if entry.finishedAdd && earlierSendUnconfirmed { return .unconfirmed }
                log.warning("the result of request \(entry.request.id.contractString) was not accepted")
                return .refused
            }
            if Self.exhaustedWorkspaceLockRetry(refusal) || Task.isCancelled || attempt == Self.reportAttempts {
                log.warning("the result of request \(entry.request.id.contractString) could not be sent")
                return .unconfirmed
            }
            // A decoded workspace-lock refusal accounts for this send.
            // A pending command, lost reply or unexpected answer does not.
            switch refusal as? LeverageClientError {
            case .refused?: break
            default: earlierSendUnconfirmed = true
            }
            try? await Task.sleep(for: pause)
            pause = min(pause * 2, .seconds(2))
        }
        return .unconfirmed
    }

    /// The statuses the API answers a request it will not take with: 400
    /// (malformed), 401 (the token ended), 404 (no such request), 409 (a
    /// refusal) and 422 (invalid, or the key was used for another body).
    static let finalStatuses: Set<Int> = [400, 401, 404, 409, 422]

    /// Whether an answer to a command says the server will never take it,
    /// however often it is sent. These, by name, and nothing else:
    ///
    /// - a transport error `malformed`, `invalid`, `key_reused`,
    ///   `not_found` or `unauthenticated`;
    /// - a refusal (409) with any code but `workspace_locked`, which ends
    ///   when the workspace is opened again;
    /// - one of `finalStatuses` with a body the client could not read.
    ///
    /// Every other answer may pass, and the same send may then be taken:
    /// the network's failure, `service_unavailable` (503),
    /// `workspace_locked` (423), a command still pending, any 5xx and any
    /// status or body the contract does not have. A transport code or a
    /// refusal code added later is not final until it is named here.
    static func isFinal(_ error: any Error) -> Bool {
        if let transport = error as? TransportError {
            switch transport.code {
            case .malformed, .invalid, .keyReused, .notFound, .unauthenticated: return true
            case .serviceUnavailable, .workspaceLocked, .deviceSessionExpired, .accountMismatch,
                 .localPasswordRequired, .localPasswordRateLimited, .boardReadLimit:
                return false
            }
        }
        switch error as? LeverageClientError {
        case .refused(let refusal)?: return refusal.code != .workspaceLocked
        case .unexpectedStatus(let status)?: return finalStatuses.contains(status)
        default: return false
        }
    }

    /// HelperClient already waited through its full retry window for this response.
    static func exhaustedWorkspaceLockRetry(_ error: any Error) -> Bool {
        (error as? TransportError)?.code == .workspaceLocked
    }

    /// Whether the same send may get past the failure: every answer that
    /// is not final.
    static func isWorthSendingAgain(_ error: any Error) -> Bool { !isFinal(error) }

    /// A `401`, with its transport body or without one.
    static func isUnauthorized(_ error: any Error) -> Bool {
        if let transport = error as? TransportError { return transport.code == .unauthenticated }
        if case LeverageClientError.unexpectedStatus(401)? = error as? LeverageClientError { return true }
        return false
    }
}

/// The results that could not be sent and are kept, by request, each with
/// the key it was first sent under, so the server takes it once however
/// often it is sent. Kept in this helper only: a helper started again has
/// a new token, at which the server ends every earlier request itself.
final class KeptResults: @unchecked Sendable {
    struct Entry: Sendable {
        let request: HelperRequest
        let result: HelperRequestResult
        let key: IdempotencyKey

        var finishedAdd: Bool { request.kind == .runAddChecks && result.outcome == .finished }
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]

    func put(_ entry: Entry) { lock.withLock { entries[entry.request.id] = entry } }
    func take(_ id: UUID) -> Entry? { lock.withLock { entries.removeValue(forKey: id) } }
    var all: [Entry] { lock.withLock { Array(entries.values) } }
}

/// The requests being done, by id, so a request handed out again while it
/// runs is not done twice.
final class RunningRequests: @unchecked Sendable {
    private struct Running {
        let credentialID: UUID?
        let task: Task<Void, Never>
        var workTask: Task<HelperRequestResult?, Never>?
    }

    private let lock = NSLock()
    private var tasks: [UUID: Running] = [:]
    private var forgotten: Set<UUID> = []
    private var cancelledRequests: Set<UUID> = []
    private var pendingCancels: Set<UUID> = []
    private var pendingCancelOrder: [UUID] = []
    static let maxPendingCancels = 1024

    func start(_ request: HelperRequest, _ work: @escaping @Sendable () async -> Void) {
        lock.withLock {
            guard tasks[request.id] == nil else { return }
            let task = Task { [self] in
                await work()
                finish(request.id)
            }
            // Stopping a run is seat work even when the request carries a credential ID.
            let credentialID = request.kind == .stopSeat ? nil : request.credentialID
            tasks[request.id] = Running(credentialID: credentialID, task: task, workTask: nil)
        }
    }

    func attachWork(_ workTask: Task<HelperRequestResult?, Never>, for requestID: UUID) {
        let shouldCancel = lock.withLock { () -> Bool in
            tasks[requestID]?.workTask = workTask
            return cancelledRequests.contains(requestID)
        }
        if shouldCancel { workTask.cancel() }
    }

    private func finish(_ id: UUID) {
        lock.withLock {
            _ = tasks.removeValue(forKey: id)
            cancelledRequests.remove(id)
        }
    }

    func isForgotten(_ credentialID: UUID) -> Bool {
        lock.withLock { forgotten.contains(credentialID) }
    }

    func isRequestCancelled(_ requestID: UUID) -> Bool {
        lock.withLock { cancelledRequests.contains(requestID) }
    }

    func wasCancelledByRequest(_ requestID: UUID) -> Bool {
        lock.withLock { cancelledRequests.contains(requestID) }
    }

    func takePendingCancel(_ requestID: UUID) -> Bool {
        lock.withLock {
            guard pendingCancels.remove(requestID) != nil else { return false }
            if let index = pendingCancelOrder.firstIndex(of: requestID) {
                pendingCancelOrder.remove(at: index)
            }
            return true
        }
    }

    /// Cancels a single running request without forgetting its credential,
    /// returning the credential ID and task to await so resources reap cleanly.
    func cancelRequest(_ requestID: UUID) -> (credentialID: UUID?, awaitWork: (@Sendable () async -> Void)?) {
        lock.withLock {
            guard let running = tasks[requestID] else {
                if pendingCancels.insert(requestID).inserted {
                    pendingCancelOrder.append(requestID)
                    if pendingCancelOrder.count > Self.maxPendingCancels {
                        let evicted = pendingCancelOrder.removeFirst()
                        pendingCancels.remove(evicted)
                    }
                }
                return (nil, nil)
            }
            cancelledRequests.insert(requestID)
            if let workTask = running.workTask {
                workTask.cancel()
                return (running.credentialID, { _ = await workTask.value })
            } else {
                // Leave the outer request task uncancelled so it notices the
                // pre-attach cancel, skips or cancels `workTask`, and delivers
                // `cancelledResult` instead of leaving `helper_request` stuck.
                return (running.credentialID, { await running.task.value })
            }
        }
    }

    func forget(_ credentialID: UUID) -> [Task<Void, Never>] {
        lock.withLock {
            guard forgotten.insert(credentialID).inserted else { return [] }
            let matching = tasks.values.filter { $0.credentialID == credentialID }
            for entry in matching { entry.workTask?.cancel() }
            return matching.map(\.task)
        }
    }

    func cancelAll() async {
        let all = lock.withLock { Array(tasks.values) }
        for entry in all {
            entry.workTask?.cancel()
            entry.task.cancel()
        }
        for entry in all { await entry.task.value }
    }
}
