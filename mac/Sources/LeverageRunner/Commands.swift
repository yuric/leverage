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

    /// The time left until `deadline` on the runner's clock, or nil when
    /// none is.
    func timeLeft(until deadline: Date) -> Duration? {
        let left = deadline.timeIntervalSince(timing.now())
        return left > 0 ? .seconds(left) : nil
    }

    /// Sends one command with `key`, never at or after `deadline` and never
    /// waiting past it (FR-128). The clock is read before each send, and
    /// each send may take only the time left: a request still in flight at
    /// the deadline is cancelled, with its transport's own timeout and
    /// retries. A network error, a 5xx or the workspace lock sends it again
    /// with the same key, after a pause that also ends by the deadline.
    func command<Result: Sendable>(
        _ name: String, key: IdempotencyKey, by deadline: Date,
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
                switch CallError(error) {
                case .cancelled: throw CancellationError()
                case .unauthenticated: throw RunnerStop.unauthenticated
                case .retry, .workspaceLocked:
                    log.warning("\(name) did not reach the server; sending it again before its deadline")
                    guard let left = timeLeft(until: deadline) else { continue }
                    try await Task.sleep(for: min(timing.errorPause, left))
                case .fatal:
                    log.error("\(name) failed: \(Self.describe(error))")
                    // The server's own refusal of the request, such as `422
                    // invalid`, took nothing. Any other answer that cannot be
                    // read may have come after the command was taken.
                    return error is TransportError ? .rejected : .unread
                }
            }
        }
    }

    /// One read, sent again after a network failure, a 5xx or the
    /// workspace lock until `deadline`, as `command(_:key:by:_:)` sends;
    /// `.failed` once the deadline has passed.
    func read<Value: Sendable>(
        _ name: String, by deadline: Date, _ fetch: @escaping @Sendable () async throws -> Value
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
                switch CallError(error) {
                case .cancelled: throw CancellationError()
                case .unauthenticated: throw RunnerStop.unauthenticated
                case .retry, .workspaceLocked:
                    guard let left = timeLeft(until: deadline) else { continue }
                    try await Task.sleep(for: min(timing.errorPause, left))
                case .fatal:
                    log.error("\(name) failed: \(Self.describe(error))")
                    if let transport = error as? TransportError, transport.code == .notFound { return .gone }
                    return .failed
                }
            }
        }
    }

    /// The server's record of the command this seat sent with `key`
    /// (`get_command`), read by `deadline`. `.gone` when the server has no
    /// such command: it never took it.
    func receipt(_ key: IdempotencyKey, by deadline: Date) async throws -> Read<PlainOutcome> {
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
