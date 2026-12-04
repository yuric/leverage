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

    /// The most of one look's time that `eventually` counts, before the
    /// run's patience. A look asks for 10 milliseconds; anything past this
    /// is the main actor serving someone else.
    static let lookAllowance = Duration.milliseconds(50)

    /// Waits until `condition` holds; returns whether it did. It stops when
    /// `timeout` times the run's patience has been counted and `extraLooks`
    /// more looks have been taken, or when twice that time has been counted
    /// (at least a second, so the extra looks fit), whichever is first.
    ///
    /// Every app test runs on the main actor, and with the tests in
    /// parallel the main actor is the run's bottleneck: siblings' drawing,
    /// text recognition and fixture work queue on it, so one look can come
    /// back seconds after it asked to. That time is the main actor serving
    /// others, not the code under test being slow, and the code under test
    /// waits in the same queue. So a look counts its time only up to
    /// `lookAllowance` (times the patience): the wait lasts as many turns
    /// of the main actor as it would on an idle one, however long the queue
    /// makes them. With the main actor free a look takes its 10
    /// milliseconds, and the wait ends on the clock as before. (This is a
    /// diagnosis from local parallel runs; CI runs the lane serially.)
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
        let allowance = Patience.scaled(lookAllowance)
        let hardStop = max(patient * 2, .seconds(1))
        var counted = Duration.zero
        var last = clock()
        var extra = extraLooks
        while true {
            if condition() { return true }
            let now = clock()
            counted += min(now - last, allowance)
            last = now
            if counted >= hardStop { break }
            if counted >= patient {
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
