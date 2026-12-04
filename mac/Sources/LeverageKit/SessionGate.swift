import Foundation

/// Whether the owner's session a client was made for may still send. The
/// app makes one for each session it opens and closes it when that session
/// ends, by Sign out or otherwise. A transport bound to it
/// (`HTTPTransport.sending(while:)`) starts each request only while it is
/// open, and checks it under the same lock that `close` takes, in the same
/// step in which it starts the request: once `close` has returned, no
/// request of that session leaves the Mac, whatever it was waiting on.
///
/// Only the session's own client is bound to it. The requests that end the
/// session, such as the device sign-out of its bearer, are made with a
/// client of their own, so closing the gate never holds them back.
public final class SessionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    /// Tests only: runs as a request is about to start, before the gate's
    /// lock is taken, the latest moment a sign-out can land before it.
    var beforeStart: (@Sendable () -> Void)?

    public init() {}

    /// Ends the session's sending. Waits for a request being started.
    public func close() { lock.withLock { open = false } }

    public var isOpen: Bool { lock.withLock { open } }

    /// Runs `start` while the gate is open, under its lock, and answers
    /// whether it ran.
    func whileOpen(_ start: () -> Void) -> Bool {
        lock.withLock {
            guard open else { return false }
            start()
            return true
        }
    }
}
