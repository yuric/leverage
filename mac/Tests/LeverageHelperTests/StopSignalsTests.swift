import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The helper and the runner turn SIGTERM and SIGINT into a stop through
/// `StopSignals.install`. A signal is ignored until its source is
/// registered, which happens on another thread after `resume()`: a stop
/// sent in between was lost, and the process ran on (#136).
@Suite("Stop signals", .timeLimit(.minutes(Patience.minutes(1))))
struct StopSignalsTests {
    final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.withLock { value += 1 } }
        var current: Int { lock.withLock { value } }
    }

    /// SIGUSR2, which nothing else in this process uses, stands in for
    /// SIGTERM. Only one test may install it: on Linux, installing the
    /// handler a second time in a process sets the signal to SIG_IGN over
    /// libdispatch's own.
    @Test("a stop signal sent as soon as install returns calls the handler")
    func signalRightAfterInstall() async throws {
        let stops = Count()
        let sources = StopSignals.install([SIGUSR2], log: Log(component: "test")) { stops.add() }
        defer { sources.forEach { $0.cancel() } }
        kill(getpid(), SIGUSR2)

        #expect(await eventually(within: 10) { stops.current == 1 },
                "the signal sent right after install returned was lost")
    }
}
