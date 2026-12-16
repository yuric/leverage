import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Whether the owner's session a client was made for may still send. The
/// app makes one for each session it opens and closes it when that session
/// ends, by Sign out or otherwise. Every client the session's screens send
/// with is bound to it: the owner's client (`HTTPTransport.sending(while:)`),
/// the subscription service's (`SubscriptionServiceClient.sending(while:)`)
/// and the hosting service's (`HostingAPI.sending(while:)`). Each starts a
/// request only through `GatedSend`, which checks the gate under the same
/// lock that `close` takes, in the same step in which it starts the request:
/// once `close` has returned, no request of that session leaves the Mac,
/// whatever it was waiting on and whichever bearer it holds.
///
/// Only the session's own clients are bound to it. The requests that end the
/// session, such as the device sign-out of its bearer and the hosted
/// session's revocation, are made with clients of their own, so closing the
/// gate never holds them back.
public final class SessionGate: @unchecked Sendable {
    private let lock = NSLock()
    private let parent: SessionGate?
    private var open = true
    /// Tests only: runs as a request is about to start, before the gate's
    /// lock is taken, the latest moment a sign-out can land before it.
    var beforeStart: (@Sendable (URLRequest?) -> Void)?

    public init() { parent = nil }

    /// Makes a gate for sending that can also end independently of the session.
    public init(parent: SessionGate) { self.parent = parent }

    /// Ends the session's sending. Waits for a request being started.
    public func close() { lock.withLock { open = false } }

    public var isOpen: Bool { whileOpen {} }

    /// Runs `start` only if the gate and its parent are open. Holds the
    /// parent lock before the child lock so either gate can stop the send.
    func whileOpen(_ start: () -> Void) -> Bool {
        guard let parent else { return whileLocallyOpen(start) }
        var started = false
        _ = parent.whileOpen { started = whileLocallyOpen(start) }
        return started
    }

    private func whileLocallyOpen(_ start: () -> Void) -> Bool {
        lock.withLock {
            guard open else { return false }
            start()
            return true
        }
    }
}

/// The one way a gated client starts a request: a data task under a
/// continuation (so it builds on Linux's FoundationNetworking too), started
/// inside the gate's lock when there is a gate, and cancelled with the task
/// that awaits it.
enum GatedSend {
    /// The gate was closed: the request was never started.
    struct Refused: Error, Equatable, Sendable {}

    static func data(
        for request: URLRequest, on session: URLSession, delegate: (any URLSessionTaskDelegate)? = nil,
        while gate: SessionGate?
    ) async throws -> (Data, URLResponse) {
        let running = RunningTask()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let response {
                        continuation.resume(returning: (data ?? Data(), response))
                    } else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                    }
                }
                if let delegate { task.delegate = delegate }
                guard running.start(task, while: gate) else {
                    // Never started, so its handler never runs.
                    continuation.resume(throwing: Refused())
                    return
                }
            }
        } onCancel: {
            running.cancel()
        }
    }
}

/// The data task of one send, so that cancelling the awaiting task cancels
/// it, also when the cancel comes before the task started.
private final class RunningTask: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    /// Starts `task`, under `gate`'s lock when there is one, so that the
    /// gate cannot close between its check and the start. A task the gate
    /// refuses is never started nor kept, so a cancel never touches it.
    func start(_ task: URLSessionDataTask, while gate: SessionGate?) -> Bool {
        gate?.beforeStart?(task.originalRequest)
        let begin = {
            let cancelNow = self.lock.withLock { () -> Bool in
                self.task = task
                return self.cancelled
            }
            task.resume()
            if cancelNow { task.cancel() }
        }
        guard let gate else {
            begin()
            return true
        }
        return gate.whileOpen(begin)
    }

    func cancel() {
        let task = lock.withLock { () -> URLSessionDataTask? in
            cancelled = true
            return self.task
        }
        task?.cancel()
    }
}
