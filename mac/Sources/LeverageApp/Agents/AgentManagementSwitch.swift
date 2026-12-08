import Foundation
import LeverageKit

/// What the app knows of the server's agent management kill switch (FR-207),
/// which is on by default. The app never sets it: the switch counts as on only
/// when the owner settings read carries `agent_management`, which the server
/// leaves out while the operator has turned it off. While the read lacks it,
/// or cannot be made, the answer is off and nothing here sends anything.
///
/// While the switch is on, this also sends the plan's agents count
/// (FR-193) when it differs from the one the server last heard, with each
/// read of it and when a plan read changes the count (FR-197). It sends
/// nothing while the plan is not known (the subscription or the plans
/// unread, or a plan the list lacks), so the server keeps refusing an
/// agent's Connect until a real count arrives; only a build with no
/// subscription service sends null, unlimited. A failed send is logged,
/// never shown, and tried again with the next read.
@MainActor
final class AgentManagementSwitch {
    private let api: any OwnerAPI
    /// What the plan allows now, nil while it is not known; `.unlimited`
    /// only for a build with no subscription service.
    private let entitlements: @MainActor () -> PlanEntitlements?
    private let log: Log
    /// The count of the last plan read, to read the settings again only when
    /// a plan read changed it.
    private var lastSeenCount: Int??
    private var sending = false

    init(
        api: any OwnerAPI, entitlements: @escaping @MainActor () -> PlanEntitlements?,
        log: Log = Log(component: "agent-management")
    ) {
        self.api = api
        self.entitlements = entitlements
        self.log = log
    }

    /// The plan's agents count, `.some(nil)` for unlimited; nil while the
    /// plan is not known.
    private var planCount: Int?? { entitlements().map { $0.limit(.agents) } }

    /// Reads the switch from the settings, and sends the plan count when it
    /// is on and the server's differs. Answers whether the switch is on.
    func read() async -> Bool {
        let settings: WorkspaceSettings
        do {
            settings = try await api.workspaceSettings()
        } catch {
            return false
        }
        guard settings.agentManagement else { return false }
        await sendCount(unless: settings)
        return true
    }

    /// A plan read ended: reads the settings only when the count has not yet
    /// been confirmed on the server.
    func planRead() async {
        guard let count = planCount else { return }
        if let seen = lastSeenCount, seen == count { return }
        _ = await read()
    }

    private func sendCount(unless settings: WorkspaceSettings) async {
        guard let count = planCount else { return }
        if settings.planAgentsCount == count, settings.planAgentsCountSentAt != nil {
            lastSeenCount = .some(count)
            return
        }
        guard !sending else { return }
        sending = true
        defer { sending = false }
        let request = ChangeWorkspaceSettingsRequest(planAgentsCount: count.map { .set($0) } ?? .clear)
        do {
            _ = try await api.changeWorkspaceSettings(request, key: IdempotencyKey())
            lastSeenCount = .some(count)
        } catch {
            if !(error is CancellationError) {
                log.warning("the plan's agents count could not be sent: \(error.localizedDescription)")
            }
        }
    }
}
