import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Turns stop signals into a call to `handler`, for the helper and the
/// runner.
public enum StopSignals {
    /// Ignores each signal in `numbers` as a signal and calls `handler` on a
    /// global queue instead, never inside the signal itself. Keep the
    /// returned sources for as long as the process should react.
    ///
    /// Returns once every source is registered. A source registers on
    /// another thread after `resume()`, and until then the signal is
    /// ignored and lost: on Linux a SIGTERM in that gap left the process
    /// running (#136). Waits at most 5 seconds, then logs a warning.
    public static func install(
        _ numbers: [Int32], log: Log, handler: @escaping @Sendable () -> Void
    ) -> [any DispatchSourceSignal] {
        let registered = DispatchGroup()
        let sources = numbers.map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler(handler: handler)
            registered.enter()
            source.setRegistrationHandler { registered.leave() }
            source.resume()
            return source
        }
        if registered.wait(timeout: .now() + 5) == .timedOut {
            log.warning("a stop signal's handler was not registered within 5 seconds")
        }
        return sources
    }
}
