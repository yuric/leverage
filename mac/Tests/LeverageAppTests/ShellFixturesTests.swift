import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageApp

/// `ShellFixtures.eventually`, the wait the app's tests use.
@MainActor
@Suite("The tests' own wait")
struct ShellFixturesTests {
    @Test("a condition that never holds ends near its timeout, not after an unbounded number of looks")
    func neverTrueIsBounded() async {
        let start = ContinuousClock.now
        let held = await ShellFixtures.eventually(timeout: .milliseconds(200)) { false }
        #expect(held == false)
        #expect(ContinuousClock.now - start < Patience.scaled(.seconds(10)))
    }

    @Test("a condition that holds only once the code under test has had a turn is still seen after the time is up")
    func turnAfterDeadline() async {
        let turned = Locked(false)
        Task { @MainActor in turned.value = true }
        let held = await ShellFixtures.eventually(timeout: .zero) { turned.value }
        #expect(held)
    }
}
