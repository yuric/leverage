import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// Manage agents on the Mac (FR-207 to FR-209), on by default since the
/// owner's ruling of 2026-12-08, behind the server's kill switch: Connect and
/// Change offer it, the roster says who added an agent, and the plan's agents
/// count goes to the server, only while the settings read says the switch is
/// on.
@MainActor
@Suite("Manage agents")
struct ManageAgentsAppTests {
    private let claudeLogin = ConnectAgentModel.CredentialChoice(
        id: AgentFixtures.loginID, provider: .claude, label: "Claude, Personal")
    private let stored = ManageAgents(
        roles: [.builder], credentialIDs: [AgentFixtures.loginID], providers: [.claude], mostAtOnce: 3)

    private func body(_ owner: FakeOwnerAPI, _ operation: ContractOperation) -> [String: JSONValue]? {
        guard case .object(let fields)? = Fixtures.calls(owner, operation).last?.body else { return nil }
        return fields
    }

    // MARK: the draft

    @Test("a new draft is on with the default limits, which send nothing")
    func draftStartsOnWithDefaults() {
        let draft = ManageAgentsDraft()
        #expect(draft.isOn && draft.usesDefaults)
        #expect(draft.roles == [.builder, .general] && draft.credentialIDs.isEmpty && draft.providers.isEmpty)
        #expect(draft.mostAtOnce == 3)
        #expect(draft.limits == nil)
        #expect(draft.isComplete)
        #expect(draft.connectSetting == .keep)
        #expect(ManageAgentsDraft.roleChoices == [.builder, .general])
        #expect(ManageAgentsDraft.providerChoices == [.claude, .codex, .gemini, .grok])
        #expect(ManageAgentsDraft.mostAtOnceChoices == Array(1...10))
    }

    @Test("limits of the owner's own need a role and a number; credentials and providers may stay empty")
    func draftOwnLimits() {
        var draft = ManageAgentsDraft()
        draft.usesDefaults = false
        #expect(draft.isComplete)
        #expect(draft.limits == ManageAgents(roles: [.builder, .general], credentialIDs: [], providers: [], mostAtOnce: 3))
        #expect(draft.connectSetting == .set(ManageAgents(
            roles: [.builder, .general], credentialIDs: [], providers: [], mostAtOnce: 3)))
        draft.roles = [.builder]
        draft.mostAtOnce = 2
        #expect(draft.limits == ManageAgents(roles: [.builder], credentialIDs: [], providers: [], mostAtOnce: 2))
        draft.mostAtOnce = 11
        #expect(!draft.isComplete && draft.connectSetting == nil)
        draft.mostAtOnce = nil
        #expect(!draft.isComplete)
        draft.mostAtOnce = 2
        draft.roles = []
        #expect(!draft.isComplete && draft.connectSetting == nil)
    }

    @Test("turned off, Connect sends null, which the server keeps as the owner's off")
    func draftOff() {
        var draft = ManageAgentsDraft()
        draft.isOn = false
        #expect(draft.isComplete && draft.connectSetting == .clear)
    }

    @Test("a stored seat's draft matches it; Change keeps, sets or clears against it")
    func draftChange() {
        var draft = ManageAgentsDraft(stored)
        #expect(draft.isOn && !draft.usesDefaults && draft.matches(stored))
        #expect(draft.change(from: stored) == .keep)
        draft.mostAtOnce = 4
        #expect(draft.change(from: stored) == .set(ManageAgents(
            roles: [.builder], credentialIDs: [AgentFixtures.loginID], providers: [.claude], mostAtOnce: 4)))
        draft.isOn = false
        #expect(draft.change(from: stored) == .clear)
        let off = ManageAgentsDraft(nil)
        #expect(!off.isOn && !off.usesDefaults)
        #expect(off.change(from: nil) == .keep)
        var turnedOn = off
        turnedOn.isOn = true
        #expect(turnedOn.change(from: nil) == .set(ManageAgents(
            roles: [.builder, .general], credentialIDs: [], providers: [], mostAtOnce: 3)))
        turnedOn.roles = []
        #expect(turnedOn.change(from: nil) == nil)
    }

    // MARK: Connect

    private func connectModel(switchOn: Bool) -> (ConnectAgentModel, FakeOwnerAPI) {
        let owner = Fixtures.owner()
        owner.script {
            $0.connectSeat = { _, key in
                .completed(SeatConnected(seatID: UUID()), key: key.value, command: .connectSeat)
            }
        }
        let model = ConnectAgentModel(
            api: owner, copy: { _ in }, onConnected: {}, agentManagement: { switchOn })
        return (model, owner)
    }

    @Test("with the switch off the form offers nothing and sends no manage_agents, whatever the draft holds")
    func connectSwitchOff() async {
        let (model, owner) = connectModel(switchOn: false)
        await model.load()
        #expect(!model.offersManageAgents)
        model.name = "Agent"
        model.manage.isOn = false
        #expect(model.canConnect)
        await model.connect()
        #expect(body(owner, .connectSeat)?["manage_agents"] == nil)
    }

    @Test("with no switch given, the form never reads one")
    func connectDefaultReadsNothing() async {
        let owner = Fixtures.owner()
        let model = ConnectAgentModel(api: owner, copy: { _ in }, onConnected: {})
        await model.load()
        #expect(!model.offersManageAgents)
        #expect(Fixtures.calls(owner, .getWorkspaceSettings).isEmpty)
    }

    @Test("with the switch on, Manage agents shows on with the default limits, and Connect sends nothing for it")
    func connectDefaultsOn() async {
        let (model, owner) = connectModel(switchOn: true)
        await model.load()
        #expect(model.offersManageAgents)
        #expect(model.manage.isOn && model.manage.usesDefaults)
        model.name = "Agent"
        #expect(model.canConnect)
        await model.connect()
        let sent = body(owner, .connectSeat)
        #expect(sent != nil && sent?["manage_agents"] == nil)
    }

    @Test("with the switch on, limits of the owner's own block Connect until complete, then are sent")
    func connectOwnLimits() async {
        let (model, owner) = connectModel(switchOn: true)
        await model.load()
        model.name = "Agent"
        model.manage.usesDefaults = false
        model.manage.roles = []
        #expect(!model.canConnect)
        model.manage.roles = [.builder]
        model.manage.mostAtOnce = 2
        model.manage.credentialIDs = [AgentFixtures.loginID]
        model.manage.providers = [.codex, .claude]
        #expect(model.canConnect)
        await model.connect()
        let sent = body(owner, .connectSeat)?["manage_agents"]?.objectValue
        #expect(sent?["roles"] == .array([.string("builder")]))
        #expect(sent?["credential_ids"] == .array([.string(AgentFixtures.loginID.contractString)]))
        #expect(sent?["providers"] == .array([.string("claude"), .string("codex")]))
        #expect(sent?["most_at_once"] == .number(2))
    }

    @Test("with the switch on and Manage agents turned off, null is sent")
    func connectTurnedOff() async {
        let (model, owner) = connectModel(switchOn: true)
        await model.load()
        model.name = "Agent"
        model.manage.isOn = false
        await model.connect()
        #expect(body(owner, .connectSeat)?["manage_agents"] == .null)
    }

    // MARK: Change

    private func changeModel(
        seat: Seat, switchOn: Bool = true
    ) -> (ChangeAgentModel, FakeOwnerAPI) {
        let owner = FakeOwnerAPI()
        owner.script { $0.changeSeat = { _, _, key in Fixtures.plain(.changeSeat, key: key) } }
        let model = ChangeAgentModel(
            api: owner, seat: seat, credentials: [claudeLogin], onChanged: {}, offersManageAgents: switchOn)
        return (model, owner)
    }

    private func seat(managing: ManageAgents?) -> Seat {
        Seat(
            id: Fixtures.builderID, name: "Boss", provider: .claude, role: .general, strengthRank: 1,
            credentialID: Fixtures.loginID, manageAgents: managing)
    }

    @Test("Change shows a seat's default limits as on and leaves them out unless changed")
    func changeShowsDefaults() async {
        let defaults = ManageAgents(
            roles: [.builder, .general], credentialIDs: [AgentFixtures.loginID], providers: [.claude], mostAtOnce: 3)
        let (model, owner) = changeModel(seat: seat(managing: defaults))
        #expect(model.manage.isOn && model.manage.matches(defaults))
        model.name = "Boss two"
        await model.save()
        #expect(body(owner, .changeSeat) == ["name": .string("Boss two")])
    }

    @Test("Change leaves manage_agents out when unchanged, and turning it off sends null")
    func changeOffAndKeep() async {
        let (model, owner) = changeModel(seat: seat(managing: stored))
        #expect(model.manage.matches(stored))
        #expect(model.request == nil)
        model.manage.isOn = false
        await model.save()
        let sent = body(owner, .changeSeat)
        #expect(sent == ["manage_agents": .null])
    }

    @Test("Change turns Manage agents on again only with a role and a number, then sends them")
    func changeOn() async {
        let (model, owner) = changeModel(seat: seat(managing: nil))
        #expect(!model.manage.isOn)
        model.manage.isOn = true
        model.manage.roles = []
        #expect(!model.canSave)
        model.manage.roles = [.builder]
        model.manage.mostAtOnce = 5
        #expect(model.canSave)
        await model.save()
        let sent = body(owner, .changeSeat)?["manage_agents"]?.objectValue
        #expect(sent?["roles"] == .array([.string("builder")]))
        #expect(sent?["credential_ids"] == .array([]))
        #expect(sent?["providers"] == .array([]))
        #expect(sent?["most_at_once"] == .number(5))
    }

    @Test("Change drops removed credential IDs from loaded manage_agents limits so saving never sends stale IDs")
    func changeDropsRemovedCredentialIDs() async {
        let removedID = UUID()
        let withStale = ManageAgents(
            roles: [.builder], credentialIDs: [AgentFixtures.loginID, removedID], providers: [.claude], mostAtOnce: 3)
        let (model, owner) = changeModel(seat: seat(managing: withStale))
        #expect(model.manage.credentialIDs == [AgentFixtures.loginID])
        #expect(model.request == nil)
        model.manage.mostAtOnce = 4
        #expect(model.canSave)
        await model.save()
        let sent = body(owner, .changeSeat)?["manage_agents"]?.objectValue
        #expect(sent?["credential_ids"] == .array([.string(AgentFixtures.loginID.contractString)]))
        #expect(sent?["most_at_once"] == .number(4))
    }

    @Test("with the switch off Change neither shows nor sends Manage agents, though the seat holds limits")
    func changeSwitchOff() async {
        let (model, owner) = changeModel(seat: seat(managing: stored), switchOn: false)
        model.name = "Boss two"
        model.manage.isOn = false
        await model.save()
        #expect(body(owner, .changeSeat) == ["name": .string("Boss two")])
    }

    // MARK: Added by

    @Test("the row says who added an agent only when the read carries it")
    func addedBy() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let plain = Fixtures.seat(Fixtures.ownID, name: "Helper")
        #expect(RosterRow(seat: plain, loginName: nil, doing: nil, now: now).addedByLine == nil)
        let added = Seat(
            id: Fixtures.ownID, name: "Helper", provider: .claude, role: .builder, addedBySeatID: Fixtures.builderID,
            addedByName: "Boss")
        #expect(RosterRow(seat: added, loginName: nil, doing: nil, now: now).addedByLine == "Added by Boss")
        let byOwner = Seat(id: Fixtures.ownID, name: "Helper", provider: .claude, role: .builder, addedByName: "Boss")
        #expect(RosterRow(seat: byOwner, loginName: nil, doing: nil, now: now).addedByLine == nil)
    }

    @Test("Remove of a seat that added agents lists them; Remove alone keeps them, the second choice removes them too")
    func removeListsAddedAgents() async {
        let added = Seat(
            id: Fixtures.ownID, name: "Helper agent", provider: .grok, role: .builder,
            addedBySeatID: Fixtures.builderID, addedByName: "Claude, Personal")
        let seats = SeatsList(
            seats: [Fixtures.seat(Fixtures.builderID, name: "Claude, Personal", credential: Fixtures.loginID), added],
            asOfSeq: 12)
        for includingAdded in [false, true] {
            let owner = Fixtures.owner(seats: seats)
            owner.script { $0.removeSeat = { _, key in Fixtures.plain(.removeSeat, key: key) } }
            let roster = RosterModel(api: owner, noteRead: { _ in })
            await roster.load()
            roster.askToRemove(Fixtures.builderID)
            #expect(roster.pendingRemoval?.addedAgents == [.init(id: Fixtures.ownID, name: "Helper agent")])
            #expect(roster.pendingRemoval?.addedLine == "It added Helper agent. They stay unless you remove them too.")
            await roster.confirmRemoval(includingAdded: includingAdded)
            let removed = Fixtures.calls(owner, .removeSeat).compactMap { $0.path["id"] }
            let expected = [Fixtures.builderID] + (includingAdded ? [Fixtures.ownID] : [])
            #expect(removed == expected.map(\.contractString))
        }
        let plain = Fixtures.owner()
        let roster = RosterModel(api: plain, noteRead: { _ in })
        await roster.load()
        roster.askToRemove(Fixtures.builderID)
        #expect(roster.pendingRemoval?.addedAgents == [] && roster.pendingRemoval?.addedLine == nil)
    }

    @Test("the Change sheet is built with the switch the roster read, and not without one")
    func rosterPassesTheSwitch() async {
        for on in [true, false] {
            let owner = Fixtures.owner()
            let roster = RosterModel(api: owner, noteRead: { _ in }, agentManagement: { on })
            await roster.prepareChange(Fixtures.builderID)
            #expect(roster.changing?.offersManageAgents == on)
        }
    }

    // MARK: the plan's agents count

    nonisolated private static func entitlements(agents: Int?) -> PlanEntitlements {
        guard let agents else { return .unlimited }
        return PlanEntitlements(
            source: .noSubscription,
            settings: PlanFeatureSettings([.agents: PlanFeatureSetting(enabled: true, limit: agents)]))
    }

    nonisolated private static func settings(
        on: Bool, count: Int? = nil, sentAt: Date? = nil
    ) -> WorkspaceSettings {
        WorkspaceSettings(
            leaseLengthSeconds: 900, checkQueueTimeoutSeconds: 60, checkRunTimeoutSeconds: 600, maximumRounds: 3,
            rerunLimit: 1, agentManagement: on, planAgentsCount: count, planAgentsCountSentAt: sentAt)
    }

    private func makeManagement(
        settings read: WorkspaceSettings?, plan: PlanEntitlements?, sendFails: Bool = false
    ) -> (AgentManagementSwitch, FakeOwnerAPI) {
        let owner = FakeOwnerAPI()
        owner.script {
            $0.workspaceSettings = {
                guard let read else { throw URLError(.cannotConnectToHost) }
                return read
            }
            $0.changeWorkspaceSettings = { _, key in
                if sendFails { throw URLError(.cannotConnectToHost) }
                return .completed(Self.settings(on: true), key: key.value, command: .changeWorkspaceSettings)
            }
        }
        return (AgentManagementSwitch(api: owner, entitlements: { plan }, log: Log(component: "test", write: { _ in })), owner)
    }

    @Test("with the switch off, or no read, nothing is sent")
    func nothingWhenOff() async {
        for read in [Self.settings(on: false), nil] {
            let (management, owner) = makeManagement(settings: read, plan: Self.entitlements(agents: 3))
            #expect(await management.read() == false)
            #expect(Fixtures.calls(owner, .changeWorkspaceSettings).isEmpty)
        }
    }

    @Test("with the switch on, the plan's agents count is sent when the server has none")
    func sendsTheCount() async {
        let (management, owner) = makeManagement(settings: Self.settings(on: true), plan: Self.entitlements(agents: 3))
        #expect(await management.read())
        #expect(body(owner, .changeWorkspaceSettings) == ["plan_agents_count": .number(3)])
    }

    @Test("a build with no subscription service sends unlimited as null")
    func sendsUnlimited() async {
        let (management, owner) = makeManagement(settings: Self.settings(on: true), plan: .unlimited)
        #expect(await management.read())
        #expect(body(owner, .changeWorkspaceSettings) == ["plan_agents_count": .null])
    }

    @Test("while the plan is not known nothing is sent, so the server keeps refusing Connect")
    func nothingWhileUnknown() async {
        let (management, owner) = makeManagement(settings: Self.settings(on: true), plan: nil)
        #expect(await management.read())
        #expect(Fixtures.calls(owner, .changeWorkspaceSettings).isEmpty)
        await management.planRead()
        #expect(Fixtures.calls(owner, .changeWorkspaceSettings).isEmpty)
    }

    @Test("a count the server already holds is not sent again, and a different one is")
    func sendsOnlyWhenDifferent() async {
        let sentAt = Date(timeIntervalSince1970: 1_780_000_000)
        let same = makeManagement(settings: Self.settings(on: true, count: 3, sentAt: sentAt), plan: Self.entitlements(agents: 3))
        #expect(await same.0.read())
        #expect(Fixtures.calls(same.1, .changeWorkspaceSettings).isEmpty)
        let unlimited = makeManagement(settings: Self.settings(on: true, count: nil, sentAt: sentAt), plan: .unlimited)
        #expect(await unlimited.0.read())
        #expect(Fixtures.calls(unlimited.1, .changeWorkspaceSettings).isEmpty)
        let different = makeManagement(settings: Self.settings(on: true, count: 2, sentAt: sentAt), plan: Self.entitlements(agents: 3))
        #expect(await different.0.read())
        #expect(body(different.1, .changeWorkspaceSettings) == ["plan_agents_count": .number(3)])
    }

    @Test("a failed send is not shown: the switch still reads on")
    func failedSend() async {
        let (management, owner) = makeManagement(
            settings: Self.settings(on: true), plan: Self.entitlements(agents: 3), sendFails: true)
        #expect(await management.read())
        #expect(Fixtures.calls(owner, .changeWorkspaceSettings).count == 1)
    }

    @Test("a plan read reads the settings again only when the count changed")
    func planReadGate() async {
        var plan = Self.entitlements(agents: 3)
        let owner = FakeOwnerAPI()
        owner.script {
            $0.workspaceSettings = { Self.settings(on: true, count: 3, sentAt: Date()) }
            $0.changeWorkspaceSettings = { _, key in
                .completed(Self.settings(on: true), key: key.value, command: .changeWorkspaceSettings)
            }
        }
        let box = Locked(plan)
        let management = AgentManagementSwitch(
            api: owner, entitlements: { box.value }, log: Log(component: "test", write: { _ in }))
        await management.planRead()
        await management.planRead()
        #expect(Fixtures.calls(owner, .getWorkspaceSettings).count == 1)
        plan = Self.entitlements(agents: 5)
        box.update { $0 = plan }
        await management.planRead()
        #expect(Fixtures.calls(owner, .getWorkspaceSettings).count == 2)
        #expect(body(owner, .changeWorkspaceSettings) == ["plan_agents_count": .number(5)])
    }

    @Test("a failed planRead retries on the next planRead with the same count and succeeds once the API answers")
    func planReadRetriesAfterFailure() async {
        let settingsAttempts = Locked(0)
        let writeAttempts = Locked(0)
        let owner = FakeOwnerAPI()
        owner.script {
            $0.workspaceSettings = {
                let attempt = settingsAttempts.update { value -> Int in
                    value += 1
                    return value
                }
                if attempt == 1 { throw URLError(.cannotConnectToHost) }
                return Self.settings(on: true)
            }
            $0.changeWorkspaceSettings = { _, key in
                let attempt = writeAttempts.update { value -> Int in
                    value += 1
                    return value
                }
                if attempt == 1 { throw URLError(.cannotConnectToHost) }
                return .completed(Self.settings(on: true), key: key.value, command: .changeWorkspaceSettings)
            }
        }
        let management = AgentManagementSwitch(
            api: owner, entitlements: { Self.entitlements(agents: 3) }, log: Log(component: "test", write: { _ in }))

        // First call fails on workspaceSettings read: must NOT cache count.
        await management.planRead()
        #expect(Fixtures.calls(owner, .getWorkspaceSettings).count == 1)
        #expect(Fixtures.calls(owner, .changeWorkspaceSettings).isEmpty)

        // Second call reads settings, fails on changeWorkspaceSettings write: must NOT cache count.
        await management.planRead()
        #expect(Fixtures.calls(owner, .getWorkspaceSettings).count == 2)
        #expect(Fixtures.calls(owner, .changeWorkspaceSettings).count == 1)

        // Third call with the same count retries and succeeds, then caches count.
        await management.planRead()
        #expect(Fixtures.calls(owner, .getWorkspaceSettings).count == 3)
        #expect(Fixtures.calls(owner, .changeWorkspaceSettings).count == 2)
        #expect(body(owner, .changeWorkspaceSettings) == ["plan_agents_count": .number(3)])

        // Fourth call with the same count is now skipped because the write succeeded.
        await management.planRead()
        #expect(Fixtures.calls(owner, .getWorkspaceSettings).count == 3)
        #expect(Fixtures.calls(owner, .changeWorkspaceSettings).count == 2)
    }
}
