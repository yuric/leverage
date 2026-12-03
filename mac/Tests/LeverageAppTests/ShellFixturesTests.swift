import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageApp

/// `ShellFixtures.eventually`, the wait the app's tests use, driven with a
/// clock of its own so that no real time passes.
@MainActor
@Suite("The tests' own wait")
struct ShellFixturesTests {
    /// A clock that moves only when the wait sleeps, by the step it is given.
    final class FakeClock {
        let base = ContinuousClock.now
        var elapsed = Duration.zero
        var sleeps = 0
        func now() -> ContinuousClock.Instant { base + elapsed }
        func sleep(step: Duration) { sleeps += 1; elapsed += step }
    }

    @Test("a condition that never holds ends at the hard stop while extra looks remain")
    func neverTrueEndsAtTheHardStop() async {
        let clock = FakeClock()
        // 500 ms a look: the time is up after 4 looks times the patience, the
        // hard stop, twice that, after 8 times the patience, so the extra
        // looks used by then, 4 times the patience, are fewer than the 50.
        let held = await ShellFixtures.eventually(
            timeout: .seconds(2), now: { clock.now() }, sleep: { _ in clock.sleep(step: .milliseconds(500)) }
        ) { false }
        #expect(held == false)
        let factor = Patience.factor
        #expect(clock.sleeps == Int((8 * factor).rounded(.up)), "it stops at the hard stop, twice the time")
        #expect(clock.sleeps - Int((4 * factor).rounded(.up)) < ShellFixtures.extraLooks, "extra looks were still left")
    }

    @Test("with no time at all it still takes its extra looks before giving up")
    func extraLooksFitAfterAZeroTimeout() async {
        let clock = FakeClock()
        _ = await ShellFixtures.eventually(
            timeout: .zero, now: { clock.now() }, sleep: { _ in clock.sleep(step: .milliseconds(10)) }
        ) { false }
        #expect(clock.sleeps == ShellFixtures.extraLooks)
    }

    @Test("a condition that holds only once the code under test has had a turn is still seen after the time is up")
    func turnAfterDeadline() async {
        let turned = Locked(false)
        Task { @MainActor in turned.value = true }
        let held = await ShellFixtures.eventually(timeout: .zero) { turned.value }
        #expect(held)
    }
}
