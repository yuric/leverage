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
        // Each look takes 40 milliseconds times the patience, inside its
        // allowance, so it counts in full: at every patience the time is up
        // after 20 looks and the hard stop, twice that, after 40, with 20
        // extra looks used of the 50.
        let step = Patience.scaled(.milliseconds(40))
        let held = await ShellFixtures.eventually(
            timeout: .milliseconds(800), now: { clock.now() }, sleep: { _ in clock.sleep(step: step) }
        ) { false }
        #expect(held == false)
        #expect(clock.sleeps == 40, "it stops at the hard stop, twice the time")
        #expect(clock.sleeps - 20 < ShellFixtures.extraLooks, "extra looks were still left")
    }

    @Test("a look the main actor answers late counts only its allowance, so the wait keeps its turns")
    func aBusyMainActorDoesNotUseUpTheWait() async {
        let clock = FakeClock()
        // Each look comes back 5 seconds (times the patience) after it asked,
        // as when siblings hold the main actor; it counts 50 milliseconds
        // times the patience. The time is up after 40 looks and the hard stop
        // after 80, as on an idle main actor, though 400 seconds have passed.
        let step = Patience.scaled(.seconds(5))
        let held = await ShellFixtures.eventually(
            timeout: .seconds(2), now: { clock.now() }, sleep: { _ in clock.sleep(step: step) }
        ) { false }
        #expect(held == false)
        #expect(clock.sleeps == 80, "the wait took the turns an idle main actor gives it")
    }

    @Test("a condition that holds after many late looks is still seen")
    func heldAfterLateLooks() async {
        let clock = FakeClock()
        let step = Patience.scaled(.seconds(5))
        let held = await ShellFixtures.eventually(
            timeout: .seconds(2), now: { clock.now() }, sleep: { _ in clock.sleep(step: step) }
        ) { clock.sleeps >= 30 }
        #expect(held, "30 looks at 5 seconds each are 150 seconds on the clock, and 1.5 counted")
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
