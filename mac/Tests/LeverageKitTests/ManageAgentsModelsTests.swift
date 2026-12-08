import Foundation
import Testing
@testable import LeverageKit

/// Manage agents (FR-207, proposed) on the owner reads, the owner commands
/// and the join read. Absent fields are the server switch off: they decode,
/// and encode back to nothing.
struct ManageAgentsModelsTests {
    private let credential = UUID(uuidString: "00000000-0000-4000-8000-000000000231")!
    private let limits = ManageAgents(
        roles: [.builder], credentialIDs: [UUID(uuidString: "00000000-0000-4000-8000-000000000231")!],
        providers: [], mostAtOnce: 2)

    private func json(_ value: some Encodable) throws -> JSONValue {
        try LeverageJSON.decoder().decode(JSONValue.self, from: LeverageJSON.encoder().encode(value))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
        try LeverageJSON.decoder().decode(type, from: Data(text.utf8))
    }

    private static let settings = """
        {"lease_length_seconds":900,"check_queue_timeout_seconds":60,"check_run_timeout_seconds":600,
         "maximum_rounds":3,"rerun_limit":1,"recovery_time_ceiling_seconds":null
        """

    @Test("settings without the switch's fields decode as switch off and encode without them")
    func settingsSwitchOff() throws {
        let read = try decode(WorkspaceSettings.self, Self.settings + "}")
        #expect(!read.agentManagement)
        #expect(read.planAgentsCount == nil)
        let written = try #require(json(read).objectValue)
        #expect(written["agent_management"] == nil)
        #expect(written["plan_agents_count"] == nil)
    }

    @Test("settings with the switch on read the plan count and when it was sent")
    func settingsSwitchOn() throws {
        let read = try decode(WorkspaceSettings.self, Self.settings
            + #","agent_management":true,"plan_agents_count":5,"plan_agents_count_sent_at":"2026-12-07T10:00:00Z"}"#)
        #expect(read.agentManagement)
        #expect(read.planAgentsCount == 5)
        #expect(read.planAgentsCountSentAt != nil)
        let unlimited = try decode(WorkspaceSettings.self, Self.settings
            + #","agent_management":true,"plan_agents_count":null,"plan_agents_count_sent_at":null}"#)
        #expect(unlimited.agentManagement && unlimited.planAgentsCount == nil)
    }

    @Test("a settings change sends the plan count only when set; clear is null for unlimited")
    func settingsRequest() throws {
        #expect(try json(ChangeWorkspaceSettingsRequest(rerunLimit: 2)).objectValue?["plan_agents_count"] == nil)
        #expect(try json(ChangeWorkspaceSettingsRequest(planAgentsCount: .set(3))).objectValue?["plan_agents_count"]
            == .number(3))
        let unlimited = try #require(json(ChangeWorkspaceSettingsRequest(planAgentsCount: .clear)).objectValue)
        #expect(unlimited["plan_agents_count"] == .null)
    }

    @Test("a seat without the added fields decodes; with them it carries who added it")
    func seatFields() throws {
        let base = """
            {"id":"00000000-0000-4000-8000-000000000001","name":"a","provider":"claude","role":"builder",
             "enabled":true,"paused":false,"permissions":{"work":true,"deliver":true,"create":true},
             "wanted_running":false
            """
        let plain = try decode(Seat.self, base + "}")
        #expect(plain.manageAgents == nil && plain.addedBySeatID == nil && plain.addedByName == nil)
        let added = try decode(Seat.self, base + """
            ,"manage_agents":{"roles":["builder"],"credential_ids":[],"providers":["claude"],"most_at_once":3},
             "added_by_seat_id":"00000000-0000-4000-8000-000000000002","added_by_name":"Boss"}
            """)
        #expect(added.manageAgents?.mostAtOnce == 3)
        #expect(added.manageAgents?.providers == [.claude])
        #expect(added.addedByName == "Boss")
        #expect(added.addedBySeatID == UUID(uuidString: "00000000-0000-4000-8000-000000000002"))
    }

    @Test("Connect leaves manage_agents out for the default limits, sends null for off, and every limit when set")
    func connectRequest() throws {
        let without = try #require(json(ConnectSeatRequest(name: "a", role: .builder)).objectValue)
        #expect(without["manage_agents"] == nil)
        let off = try #require(json(ConnectSeatRequest(name: "a", role: .builder, manageAgents: .clear)).objectValue)
        #expect(off["manage_agents"] == .null)
        let with = try #require(json(ConnectSeatRequest(name: "a", role: .general, manageAgents: .set(limits))).objectValue)
        let written = try #require(with["manage_agents"]?.objectValue)
        #expect(written["roles"] == .array([.string("builder")]))
        #expect(written["credential_ids"] == .array([.string(credential.contractString)]))
        #expect(written["providers"] == .array([]))
        #expect(written["most_at_once"] == .number(2))
    }

    @Test("Change leaves manage_agents out when kept, sends null to turn it off, the limits to set")
    func changeRequest() throws {
        #expect(try json(ChangeSeatRequest(name: "b")).objectValue?["manage_agents"] == nil)
        #expect(try json(ChangeSeatRequest(manageAgents: .clear)).objectValue?["manage_agents"] == .null)
        #expect(try json(ChangeSeatRequest(manageAgents: .set(limits))).objectValue?["manage_agents"]?["most_at_once"]
            == .number(2))
    }

    @Test("join instructions carry the limits and the adder only when the server sends them")
    func join() throws {
        let base = #"{"text":"t","role":"builder","connection":"mcp","permissions":{"work":true,"deliver":true,"create":true},"models":null"#
        let plain = try decode(JoinInstructions.self, base + "}")
        #expect(plain.manageAgents == nil && plain.addedBySeatID == nil)
        let written = try #require(json(plain).objectValue)
        #expect(written["manage_agents"] == nil && written["added_by_seat_id"] == nil)
        let full = try decode(JoinInstructions.self, base + """
            ,"manage_agents":{"roles":["builder"],"credential_ids":[],"providers":[],"most_at_once":1},
             "added_by_seat_id":"00000000-0000-4000-8000-000000000002"}
            """)
        #expect(full.manageAgents?.roles == [.builder])
        #expect(full.addedBySeatID != nil)
    }
}
