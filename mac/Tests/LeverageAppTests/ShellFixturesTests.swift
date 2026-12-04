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

    // These tests pin the patience at 1, so that the counts are exact: a
    // fractional `LEVERAGE_TEST_PATIENCE`, such as 1.1, scales the steps and
    // the deadline separately, and Duration rounding can move the last look
    // by one.

    @Test("a condition that never holds ends at the hard stop while extra looks remain")
    func neverTrueEndsAtTheHardStop() async {
        let clock = FakeClock()
        // Each sleep takes 40 milliseconds, inside its allowance, so it
        // counts in full: the time is up after 20 looks and the hard stop,
        // twice that, after 40, with 20 extra looks used of the 50.
        let held = await ShellFixtures.eventually(
            timeout: .milliseconds(800), patience: 1, now: { clock.now() },
            sleep: { _ in clock.sleep(step: .milliseconds(40)) }
        ) { false }
        #expect(held == false)
        #expect(clock.sleeps == 40, "it stops at the hard stop, twice the time")
        #expect(clock.sleeps - 20 < ShellFixtures.extraLooks, "extra looks were still left")
    }

    @Test("a sleep the main actor answers late counts only its allowance, so the wait keeps its turns")
    func aBusyMainActorDoesNotUseUpTheWait() async {
        let clock = FakeClock()
        // Each sleep comes back 5 seconds after it asked, as when siblings
        // hold the main actor; it counts 50 milliseconds. The time is up
        // after 40 looks and the hard stop after 80, as on an idle main
        // actor, though 400 seconds have passed.
        let held = await ShellFixtures.eventually(
            timeout: .seconds(2), patience: 1, now: { clock.now() },
            sleep: { _ in clock.sleep(step: .seconds(5)) }
        ) { false }
        #expect(held == false)
        #expect(clock.sleeps == 80, "the wait took the turns an idle main actor gives it")
    }

    @Test("a condition that holds after many late sleeps is still seen")
    func heldAfterLateLooks() async {
        let clock = FakeClock()
        let held = await ShellFixtures.eventually(
            timeout: .seconds(2), patience: 1, now: { clock.now() },
            sleep: { _ in clock.sleep(step: .seconds(5)) }
        ) { clock.sleeps >= 30 }
        #expect(held, "30 sleeps of 5 seconds each are 150 seconds on the clock, and 1.5 counted")
    }

    @Test("the condition's own time counts in full, so a slow condition uses up the wait")
    func aSlowConditionCountsInFull() async {
        let clock = FakeClock()
        var looks = 0
        // Each look takes a second of the test's own work, such as drawing
        // and reading the window; the sleeps take no time. The time is up
        // after 2 looks and the hard stop, 4 seconds, after 4; the wait then
        // looks once more before it answers.
        let held = await ShellFixtures.eventually(
            timeout: .seconds(2), patience: 1, now: { clock.now() },
            sleep: { _ in clock.sleep(step: .zero) }
        ) {
            looks += 1
            clock.elapsed += .seconds(1)
            return false
        }
        #expect(held == false)
        #expect(looks == 5, "4 looks to the hard stop and the last one: \(looks)")
        #expect(clock.sleeps == 3)
    }

    @Test("with no time at all it still takes its extra looks before giving up")
    func extraLooksFitAfterAZeroTimeout() async {
        let clock = FakeClock()
        _ = await ShellFixtures.eventually(
            timeout: .zero, patience: 1, now: { clock.now() },
            sleep: { _ in clock.sleep(step: .milliseconds(10)) }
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
