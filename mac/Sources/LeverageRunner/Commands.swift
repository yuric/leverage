import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LeverageKit

/// What one command came to, once any retry is over.
enum Sent<Result: Sendable>: Sendable {
    case completed(Result?)
    case refused(RefusalCode)
    /// A failure no retry mends (a transport error such as `422 invalid`,
    /// an answer that cannot be read): the flow releases.
    case failed
}

/// What one read came to.
enum Read<Value: Sendable>: Sendable {
    case value(Value)
    case refused(RefusalCode)
    /// `404`: the work is gone, or was never the seat's (HD-9).
    case gone
    case failed
}

/// What one command of a mention attempt came to by the attempt's
/// deadline (FR-128).
enum Bounded<Result: Sendable>: Sendable {
    case completed(Result?)
    case refused(RefusalCode)
    /// Taken, and waiting on a rule check: the caller decides what it needs
    /// of it.
    case pending
    /// The server refused the request itself, such as `422 invalid`: it
    /// took nothing.
    case rejected
    /// The server answered, but the answer cannot be read: it may have
    /// taken the command. Its record under the same key says.
    case unread
    /// The deadline came first: not taken by then, or no answer by then.
    case expired
}

/// The runner's own reasons to stop the whole loop.
enum RunnerStop: Error, Equatable {
    /// `401`: the seat's token is no longer good (exit code 3).
    case unauthenticated
}

/// What a refusal does to a flow (CL-31).
enum RefusalAction: Equatable {
    /// Read the briefing again, acknowledge it and go on from there.
    case restart
    /// On hold: end the tool, stop heartbeating, keep asking what is next.
    case pause
    /// The lease or the task is gone: end the flow, release nothing.
    case end
    /// Anything else: give the work back.
    case release

    init(_ code: RefusalCode) {
        switch code {
        case .briefingChanged, .briefingNotAcknowledged, .criteriaIncomplete: self = .restart
        case .onHold: self = .pause
        case .leaseExpired, .taskCancelled, .notHolder: self = .end
        default: self = .release
        }
    }

    /// Whether the refusal asks for the briefing to be acknowledged (HD-9).
    static func asksForAcknowledgement(_ code: RefusalCode) -> Bool {
        code == .briefingNotAcknowledged || code == .briefingChanged
    }
}

/// How the runner treats an error from a call.
enum CallError {
    case cancelled
    case unauthenticated
    /// The request or its answer may have been lost: send it again, with
    /// the same key for a command.
    case retry
    case workspaceLocked
    case fatal

    init(_ error: any Error) {
        if error is CancellationError || Task.isCancelled {
            self = .cancelled
        } else if let transport = error as? TransportError {
            switch transport.code {
            case .unauthenticated: self = .unauthenticated
            case .workspaceLocked: self = .workspaceLocked
            default: self = .fatal
            }
        } else if error is URLError {
            self = .retry
        } else if case LeverageClientError.unexpectedStatus(let status) = error, status >= 500 {
            self = .retry
        } else {
            self = .fatal
        }
    }
}

/// What the loop and its flows share.
struct FlowContext: Sendable {
    let api: any AgentAPI
    let driver: any ToolDriver
    let timing: RunnerTiming
    let log: Log
    let state: RunnerState
    let workRoot: URL
    let home: String
    /// Leverage's support folder, which no task's tool is run in.
    let supportFolder: String
    /// What a failed tool run means for the account (HD-5).
    let interruption: Interruption
    /// Where a mention reply's or a recommendation's run gets a new folder
    /// of its own, outside the work root: the system's temporary folder
    /// (FR-131, FR-139).
    var isolatedRoot: URL = FileManager.default.temporaryDirectory
    /// The transcript of each run this runner makes on a task (FR-200).
    var transcripts = TranscriptBook()
    /// What a transcript never holds: the seat's token and a run's API
    /// token (FR-200).
    var redaction: TranscriptRedaction = .none
    /// Where a builder's earlier runs' transcripts get a new folder of their
    /// own, outside the work folder: the system's temporary folder (FR-201).
    var transcriptRoot: URL = FileManager.default.temporaryDirectory
    /// Whether each claim this runner made said the server's subagents
    /// switch is on (FR-219).
    var subagentSwitch = SubagentSwitchBook()

    /// What decides where a tool may be run.
    var places: WorkFolder.Places {
        WorkFolder.Places(home: home, supportFolder: supportFolder, workRoot: workRoot)
    }

    /// Sends one command with a key of its own. A network failure sends it
    /// again with the same key, after a pause of at most 2 seconds, for as
    /// long as it takes: a lease that ends meanwhile shows as `lease_expired`
    /// when the server answers again. A pending outcome is asked for by its
    /// key until it is decided.
    func command<Result: Sendable>(
        _ name: String, key: IdempotencyKey = IdempotencyKey(),
        _ send: @Sendable (IdempotencyKey) async throws -> CommandOutcome<Result>
    ) async throws -> Sent<Result> {
        var waitingForUnlock = false
        while true {
            do {
                let outcome = try await send(key)
                switch outcome.outcome {
                case .completed: return .completed(outcome.result)
                case .refused:
                    let code = outcome.refusal?.code ?? .invalidState
                    log.info("\(name) refused: \(code.rawValue)")
                    return .refused(code)
                case .pending:
                    guard try await waitWhilePending(key) else { return .refused(.leaseExpired) }
                }
            } catch {
                let cause = CallError(error)
                switch cause {
                case .cancelled: throw CancellationError()
                case .unauthenticated: throw RunnerStop.unauthenticated
                case .retry, .workspaceLocked:
                    if case .workspaceLocked = cause { waitingForUnlock = true }
                    if waitingForUnlock {
                        guard try await waitForWorkspace() else { return .refused(.leaseExpired) }
                    } else {
                        log.warning("\(name) did not reach the server; sending it again")
                        try await Task.sleep(for: timing.errorPause)
                    }
                case .fatal:
                    log.error("\(name) failed: \(Self.describe(error))")
                    return .failed
                }
            }
        }
    }

    /// One read, sent again after a network failure.
    func read<Value: Sendable>(_ name: String, _ fetch: @Sendable () async throws -> Value) async throws
        -> Read<Value> {
        var waitingForUnlock = false
        while true {
            do {
                return .value(try await fetch())
            } catch LeverageClientError.refused(let refusal) {
                log.info("\(name) refused: \(refusal.code.rawValue)")
                return .refused(refusal.code)
            } catch {
                let cause = CallError(error)
                switch cause {
                case .cancelled: throw CancellationError()
                case .unauthenticated: throw RunnerStop.unauthenticated
                case .retry, .workspaceLocked:
                    if case .workspaceLocked = cause { waitingForUnlock = true }
                    if waitingForUnlock {
                        guard try await waitForWorkspace() else { return .refused(.leaseExpired) }
                    } else {
                        try await Task.sleep(for: timing.errorPause)
                    }
                case .fatal:
                    log.error("\(name) failed: \(Self.describe(error))")
                    if let transport = error as? TransportError, transport.code == .notFound { return .gone }
                    return .failed
                }
            }
        }
    }

    /// The deadline `endsAt` names, on the runner's monotonic clock. Read
    /// once, when an attempt starts: from then on moving the Mac's clock
    /// changes nothing (FR-128).
    func deadline(at endsAt: Date) -> ContinuousClock.Instant {
        timing.instant() + .seconds(endsAt.timeIntervalSince(timing.now()))
    }

    /// The time left until `deadline`, or nil when none is.
    func timeLeft(until deadline: ContinuousClock.Instant) -> Duration? {
        let left = deadline - timing.instant()
        return left > .zero ? left : nil
    }

    /// What an error from a deadline-bounded call says about the command.
    ///
    /// The API writes a command's record in the transaction that runs it,
    /// and an error rolls that transaction back: no error answer means the
    /// command was taken. Only an answer about this request settles that it
    /// never will be. Any other answer says nothing about this request, and
    /// may answer a later send while an earlier one, whose answer was lost,
    /// was taken; that send is repeated under the same key, which returns
    /// the first outcome.
    ///
    /// | Answer                                       | Where the API gives it                         | Then         |
    /// |----------------------------------------------|------------------------------------------------|--------------|
    /// | 400 `malformed`, 422 `invalid`               | this request's body, the same on every send    | not taken    |
    /// | 404 `not_found`                              | this request's path or target, the same on every send; a send the API took answers its record instead | not taken |
    /// | 422 `key_reused`                             | the record under the key, of another body      | read record  |
    /// | 401 `unauthenticated`                        | the seat's token                               | runner stops |
    /// | 401 `device_session_expired`, 403, 422 `local_password_required`, 423, 429 | the workspace's access, before the key | send again |
    /// | 503 `service_unavailable`                    | the release permit, before the key             | send again   |
    /// | another 5xx, no answer, a network error      | anywhere                                       | send again   |
    /// | another status, a body that cannot be read   | anywhere                                       | read record  |
    enum Settles: Equatable {
        case cancelled, unauthenticated
        case notTaken
        case sendAgain
        case readRecord

        init(_ error: any Error) {
            if case .cancelled = CallError(error) {
                self = .cancelled
            } else if let transport = error as? TransportError {
                switch transport.code {
                case .unauthenticated: self = .unauthenticated
                case .malformed, .invalid, .notFound: self = .notTaken
                case .keyReused: self = .readRecord
                case .deviceSessionExpired, .accountMismatch, .workspaceLocked, .localPasswordRateLimited,
                     .serviceUnavailable, .localPasswordRequired, .boardReadLimit:
                    self = .sendAgain
                }
            } else if error is URLError {
                self = .sendAgain
            } else if case LeverageClientError.unexpectedStatus(let status) = error, status >= 500 {
                self = .sendAgain
            } else {
                self = .readRecord
            }
        }
    }

    /// Sends one command with `key`, never at or after `deadline` and never
    /// waiting past it (FR-128). The clock is read before each send, and
    /// each send may take only the time left: a request still in flight at
    /// the deadline is cancelled, with its transport's own timeout and
    /// retries. An answer that does not settle the command (`Settles`) sends
    /// it again with the same key, after a pause that also ends by the
    /// deadline.
    func command<Result: Sendable>(
        _ name: String, key: IdempotencyKey, by deadline: ContinuousClock.Instant,
        _ send: @escaping @Sendable (IdempotencyKey) async throws -> CommandOutcome<Result>
    ) async throws -> Bounded<Result> {
        while true {
            guard let left = timeLeft(until: deadline) else {
                log.warning("\(name) was not taken by its deadline; not sending it again")
                return .expired
            }
            do {
                guard let outcome = try await within(left, { try await send(key) }) else { continue }
                switch outcome.outcome {
                case .completed: return .completed(outcome.result)
                case .refused:
                    let code = outcome.refusal?.code ?? .invalidState
                    log.info("\(name) refused: \(code.rawValue)")
                    return .refused(code)
                case .pending: return .pending
                }
            } catch {
                switch Settles(error) {
                case .cancelled: throw CancellationError()
                case .unauthenticated: throw RunnerStop.unauthenticated
                case .sendAgain:
                    log.warning("\(name) was not answered for itself (\(Self.describe(error))); sending it again before its deadline")
                    try await pause(until: deadline)
                case .notTaken:
                    log.error("\(name) failed: \(Self.describe(error))")
                    return .rejected
                case .readRecord:
                    log.error("\(name) failed: \(Self.describe(error))")
                    return .unread
                }
            }
        }
    }

    /// One read, sent again until `deadline` on any answer that is not
    /// about what it reads (`Settles`), as `command(_:key:by:_:)` sends;
    /// `.gone` on `404`, `.failed` once the deadline has passed.
    func read<Value: Sendable>(
        _ name: String, by deadline: ContinuousClock.Instant, _ fetch: @escaping @Sendable () async throws -> Value
    ) async throws -> Read<Value> {
        while true {
            guard let left = timeLeft(until: deadline) else {
                log.warning("\(name) had no answer by its deadline")
                return .failed
            }
            do {
                guard let value = try await within(left, fetch) else { continue }
                return .value(value)
            } catch LeverageClientError.refused(let refusal) {
                log.info("\(name) refused: \(refusal.code.rawValue)")
                return .refused(refusal.code)
            } catch {
                switch Settles(error) {
                case .cancelled: throw CancellationError()
                case .unauthenticated: throw RunnerStop.unauthenticated
                case .sendAgain: try await pause(until: deadline)
                case .notTaken, .readRecord:
                    log.error("\(name) failed: \(Self.describe(error))")
                    if let transport = error as? TransportError, transport.code == .notFound { return .gone }
                    return .failed
                }
            }
        }
    }

    /// The pause after an answer that is sent again, ended by `deadline`.
    func pause(until deadline: ContinuousClock.Instant) async throws {
        guard let left = timeLeft(until: deadline) else { return }
        try await Task.sleep(for: min(timing.errorPause, left))
    }

    /// The server's record of the command this seat sent with `key`
    /// (`get_command`), read by `deadline`. `.gone` when the server has no
    /// such command: it never took it.
    func receipt(_ key: IdempotencyKey, by deadline: ContinuousClock.Instant) async throws -> Read<PlainOutcome> {
        let api = api
        return try await read("get_command", by: deadline) { try await api.command(key: key) }
    }

    /// `body`'s answer, or nil when `limit` passes first; `body` is then
    /// cancelled, with any request it has in flight.
    private func within<Value: Sendable>(
        _ limit: Duration, _ body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value? {
        try await withThrowingTaskGroup(of: Value?.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(for: limit)
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    private func waitForWorkspace() async throws -> Bool {
        let now = ContinuousClock.now
        let next = now + timing.errorPause
        let deadline = state.lockRetryDeadline
        guard deadline.map({ now < $0 }) ?? true else { return false }
        try await Task.sleep(until: min(next, deadline ?? next), clock: .continuous)
        return state.lockRetryDeadline.map { ContinuousClock.now < $0 } ?? true
    }

    private func waitWhilePending(_ key: IdempotencyKey) async throws -> Bool {
        while true {
            try await Task.sleep(for: timing.errorPause)
            switch try await read("get_command", { try await api.command(key: key) }) {
            case .value(let outcome) where outcome.outcome == .pending: continue
            case .refused(.leaseExpired): return false
            default: return true
            }
        }
    }

    /// An error for a log line: its type and code, never a body.
    static func describe(_ error: any Error) -> String {
        if let transport = error as? TransportError { return "\(transport.status) \(transport.code.rawValue)" }
        if let client = error as? LeverageClientError { return "\(client)" }
        return String(describing: type(of: error))
    }
}

/// What the runner holds and how its tool runs have gone, shared by the
/// loop, its flows and the stop.
final class RunnerState: @unchecked Sendable {
    enum Held: Equatable, Sendable {
        case nothing
        case task(UUID)
        case review(UUID)
    }

    private let lock = NSLock()
    private var heldNow: Held = .nothing
    private var failures = 0
    private var giveBacks = 0
    private var lastGivenBack: Held = .nothing
    private var stoppedAccount: RunEndReport?
    private var retryDeadline: ContinuousClock.Instant?

    var held: Held { lock.withLock { heldNow } }
    func hold(_ held: Held) { lock.withLock { heldNow = held } }

    /// Convert a deadline when the server supplies it, before a wall-clock
    /// step can change how long an in-flight command waits.
    var lockRetryDeadline: ContinuousClock.Instant? { lock.withLock { retryDeadline } }
    func setLockRetryDeadline(_ due: Date?, now: Date = Date()) {
        lock.withLock { retryDeadline = due.map { ContinuousClock.now + .seconds($0.timeIntervalSince(now)) } }
    }

    /// Failed tool runs in a row (CL-22).
    var consecutiveToolFailures: Int { lock.withLock { failures } }
    func toolAnswered() { lock.withLock { failures = 0 } }
    func toolFailed() { lock.withLock { failures += 1 } }

    /// Flows in a row that ended by giving their work back, for whatever
    /// reason: a failed tool run, a work reference that is no local folder,
    /// a tool that says it cannot do it, a command that failed. The server
    /// offers released work straight back to the seat, so three in a row
    /// end the runner as three failed tool runs do (CL-22). Only a flow
    /// that finished its work starts the count again: an answer of the tool
    /// does not, since a tool that answers "cannot" every time has answered.
    var consecutiveGiveBacks: Int { lock.withLock { giveBacks } }
    /// The work the last such flow gave back, for a log line.
    var lastGiveBack: Held { lock.withLock { lastGivenBack } }
    func gaveBack(_ work: Held) {
        lock.withLock {
            giveBacks += 1
            lastGivenBack = work
        }
    }
    func workFinished() { lock.withLock { giveBacks = 0 } }

    /// Counts how one flow ended.
    func flowEnded(_ end: FlowEnd, of work: Held) {
        switch end {
        case .released: gaveBack(work)
        case .finished: workFinished()
        case .paused, .ended, .accountStopped: break
        }
    }

    /// The report of the account that stopped, once a flow found it (HD-6).
    var accountStop: RunEndReport? { lock.withLock { stoppedAccount } }
    func accountStopped(_ report: RunEndReport) { lock.withLock { stoppedAccount = report } }
}
