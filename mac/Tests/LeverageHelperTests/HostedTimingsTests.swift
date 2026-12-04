import Testing

@testable import LeverageHelper

/// The helper follows a deploy and a removal at least as long as the
/// hosting service's own limits (hosting-api.md, "The deploy object" and
/// "Remove a task's app"), so it never reports a deploy failed that can
/// still go live, and its calls start again a removal whose worker stopped.
struct HostedTimingsTests {
    /// No deploy step up to the switch begins 15 minutes after the deploy
    /// started (Deployer::DEADLINE); a switch begun just before has 2
    /// minutes for itself and its receipt.
    static let serviceDeployDeadline: Duration = .seconds(900)
    static let switchAndReceipt: Duration = .seconds(120)
    /// A removal still running 15 minutes after its worker was started is
    /// started again by the next call (Remover::RESTART_AFTER).
    static let removalRestartAfter: Duration = .seconds(900)

    @Test func aDeployIsFollowedPastTheServicesDeadline() {
        let follow = HostedTimings.standard.followAtMost
        #expect(follow == Self.serviceDeployDeadline + Self.switchAndReceipt)
        #expect(follow > Self.removalRestartAfter)
    }
}
