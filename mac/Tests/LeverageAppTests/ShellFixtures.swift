import Foundation
import LeverageKit
import LeverageTestSupport

@testable import LeverageApp

/// What the shell's tests share: made-up values and a rig that builds an
/// `AppModel` on the fakes. Nothing here touches the network, Docker or the
/// Keychain.
enum ShellFixtures {
    static let apiURL = URL(string: "http://127.0.0.1:47130")!
    /// Obviously not a token; the made-up value tests use for a session.
    static let madeUpSessionToken = "made-up-session-token"
    static let madeUpEmail = "owner@example.invalid"
    static let madeUpPassword = "made-up-password"

    static func unauthenticated() -> TransportError {
        TransportError(code: .unauthenticated, message: "Sign in again.")
    }

    static func sessionAnswer(key: String, command: CommandName, expiresAt: Date? = nil) -> CommandOutcome<OwnerSessionAnswer> {
        .completed(
            .shown(OwnerSession(userID: UUID(), sessionToken: madeUpSessionToken, createdAt: Date(), expiresAt: expiresAt)),
            key: key, command: command)
    }

    static func repeatedAnswer(key: String, command: CommandName) -> CommandOutcome<OwnerSessionAnswer> {
        .completed(
            .repeated(OwnerSessionRepeated(userID: UUID(), createdAt: Date())), key: key, command: command)
    }

    /// A health read. The orchestrator is online unless a test says otherwise:
    /// the contract's default would be `not_set_up`, which now has a sentence.
    static func health(
        sweepLate: Bool = false, backupLate: Bool = false, orchestrator: OrchestratorState = .online,
        waitingChecks: Int = 0
    ) -> SystemHealth {
        SystemHealth(
            sweepLastRanAt: Date(), sweepLate: sweepLate, helperLastReportedAt: Date(), queuedHelperRequests: 0,
            readyTasks: 0, waitingReviews: 0, orchestrator: orchestrator, backupLastRanAt: backupLate ? nil : Date(),
            backupLate: backupLate, waitingChecks: waitingChecks)
    }

    static func event(seq: Int) -> EventRecord {
        EventRecord(id: UUID(), workspaceID: UUID(), seq: seq, at: Date(), type: .taskCreated, actorKind: .owner)
    }

    /// Looks `eventually` still takes after its time is up: enough that the
    /// code under test has had a turn on the main actor, few enough that a
    /// wait that never holds ends near its timeout.
    static let extraLooks = 50

    /// Waits until `condition` holds; returns whether it did. It stops when
    /// `timeout` times the run's patience has passed and `extraLooks` more
    /// looks have been taken, or at twice that time (at least a second, so the
    /// extra looks fit), whichever is first.
    ///
    /// Every app test runs on the main actor, and with the tests in
    /// parallel a sibling's drawing or fixture work can keep the main actor
    /// for seconds. Time spent that way is not the code under test being
    /// slow, so the clock alone could end the wait before the code under
    /// test had a turn; each extra look gives it one. (This is a diagnosis
    /// from local parallel runs; CI runs the lane serially.)
    ///
    /// `now` and `sleep` are a test-only seam for the helper's own test; the
    /// defaults are the real clock and `Task.sleep`.
    @MainActor
    static func eventually(
        timeout: Duration = .seconds(20),
        now clock: @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let patient = Patience.scaled(timeout)
        let start = clock()
        let deadline = start + patient
        let hardStop = start + max(patient * 2, .seconds(1))
        var extra = extraLooks
        while true {
            if condition() { return true }
            let now = clock()
            if now >= hardStop { break }
            if now >= deadline {
                if extra == 0 { break }
                extra -= 1
            }
            // Every app test runs on the main actor: a looser look leaves
            // it to the code under test.
            await sleep(.milliseconds(10))
        }
        return condition()
    }
}

/// One address and token the app asked its owner-API factory for.
struct FactoryCall: Equatable, Sendable {
    let url: URL
    let token: String?
}

/// An `AppModel` on the fakes, with its calls to the owner-API factory
/// recorded. Every API the factory builds is the same `FakeOwnerAPI`.
@MainActor
final class ShellRig {
    let runtime = FakeAppRuntime()
    let owner = FakeOwnerAPI()
    let factoryCalls = Locked<[FactoryCall]>([])

    func makeModel(pollInterval: Duration = .milliseconds(5)) -> AppModel {
        let owner = owner
        let calls = factoryCalls
        return AppModel(
            runtime: runtime,
            makeOwnerAPI: { url, token in
                calls.update { $0.append(FactoryCall(url: url, token: token)) }
                return owner
            },
            pollInterval: pollInterval)
    }

    /// The signed-in window's screens over this rig, without a sign-in, for
    /// the hosted account `subscriptionAccount`.
    @MainActor
    func context(subscriptionAccount: UUID?) -> ScreenContext {
        ScreenContext(
            owner: owner, feed: EventFeed(owner: owner),
            health: HealthLineModel(owner: owner, helper: runtime.helper), runtime: runtime,
            subscriptionAccount: subscriptionAccount)
    }

    /// The owner answers the setup read, and the sign-in and setup commands
    /// with a made-up session.
    func scriptSignIn(ownerExists: Bool) {
        owner.script {
            $0.setupState = { SetupState(ownerExists: ownerExists) }
            $0.createOwner = { _, key in ShellFixtures.sessionAnswer(key: key.value, command: .createOwner) }
            $0.signIn = { _, key in ShellFixtures.sessionAnswer(key: key.value, command: .signIn) }
            $0.signOut = { key in .completed(.object([:]), key: key.value, command: .signOut) }
            $0.systemHealth = { ShellFixtures.health() }
        }
    }
}
