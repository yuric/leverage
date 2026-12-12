import AppKit
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

@MainActor
@Suite("Agent globe (FR-005, FR-121 to FR-124)")
struct AgentGlobeTests {
    @Test("The whole roster remains available without a globe if names, cards or markers cannot fit")
    func fallback() throws {
        let floor = try snapshot()
        let size = CGSize(width: 920, height: 380)
        let globe = try #require(AgentGlobeLayout(floor: floor, available: size))
        #expect(globe.markers.map(\.id) == floor.cards.map(\.id))
        #expect(globe.width <= size.width - 290)
        #expect(globe.width * 2 + 12 <= size.width)
        #expect(AgentGlobeLayout(floor: floor, available: CGSize(width: 530, height: 380)) == nil)
        #expect(AgentGlobeLayout(floor: floor, available: CGSize(width: 920, height: 120)) == nil)
        let crowded = try snapshot(extraSeats: 48)
        #expect(AgentGlobeLayout(floor: crowded, available: size) == nil)
        let longName = try snapshot(name: String(repeating: "A", count: 90))
        #expect(AgentGlobeLayout(floor: longName, available: size) == nil)
    }

    @Test("A paused, disconnected marker shows both the floor state and the connection")
    func disconnectedWhilePaused() throws {
        let size = CGSize(width: 800, height: 350)
        let paused = try snapshot(state: "paused", offline: true)
        let layout = try #require(AgentGlobeLayout(floor: paused, available: size))
        let globe = AgentGlobe(layout: layout, selected: nil, select: { _ in })
        let probe = HostedViewProbe(globe, width: layout.width, height: size.height)
        let text = try probe.text()
        #expect(text.contains("paused"))
        #expect(text.contains("not connected"))
        #expect(!text.contains("connected by prompt"))
    }

    @Test("A marker reveals its card, a card selects its marker and live refresh removes only disabled seats")
    func liveSelection() async throws {
        let owner = FakeOwnerAPI()
        let initial = try snapshot()
        owner.script { $0.agentFloor = { _ in initial } }
        let model = AgentFloorModel(api: owner)
        await model.load()
        let view = AgentFloorContent(
            floor: model, roster: RosterModel(api: owner, noteRead: { _ in }),
            needsYou: NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in }),
            connect: {}, openCredentials: {}, openTask: { _ in }, openItem: { _ in })
            .environment(\.themeLayout, ThemeLayout(agentGlobe: true))
        AXProbe.enableAccessibility()
        let probe = HostedViewProbe(view, width: 920, height: 420)
        let host = probe.host

        func selected(_ name: String) throws -> Bool {
            let control = try #require(AXProbe.control(name, in: host))
            try #require(control.responds(to: NSSelectorFromString("isAccessibilitySelected")))
            return control.value(forKey: "isAccessibilitySelected") as? Bool == true
        }

        #expect(AXProbe.contains("2 idle · Reported spend today $14.62 · 6 done today", in: host))
        #expect(AXProbe.contains("Actions for Atlas", in: host))
        #expect(AXProbe.control("Add agent", in: host) != nil)
        let atlas = try #require(AXProbe.control("Atlas", in: host))
        AXProbe.press(atlas)
        probe.settle()
        #expect(try selected("Atlas, General · Idle"))
        AXProbe.press(try #require(AXProbe.control("Details", in: host)))
        probe.settle()
        #expect(AXProbe.contains("Connected by prompt.", in: host))
        #expect(try selected("Atlas"))
        let nova = try #require(AXProbe.control("Nova, General · Idle", in: host))
        AXProbe.press(nova)
        probe.settle()
        #expect(try selected("Nova"))
        #expect(try !selected("Atlas"))

        let disconnected = try snapshot(state: "not_connected")
        owner.script { $0.agentFloor = { _ in disconnected } }
        await model.load()
        probe.settle()
        #expect(try selected("Nova, General · Not connected"))
        let marker = try #require(AXProbe.control("Nova", in: host))
        #expect(AXProbe.stringValue(marker)?.contains("Not connected") == true)

        let disabled = try snapshot(disabled: true)
        owner.script { $0.agentFloor = { _ in disabled } }
        await model.load()
        probe.settle()
        #expect(AXProbe.control("Nova", in: host) == nil)
        #expect(AXProbe.control("Nova, General · Not connected", in: host) == nil)
        let disclosure = try #require(AXProbe.all(in: host).first { AXProbe.text(of: $0) == "Turned-off agents" })
        AXProbe.press(disclosure)
        probe.settle()
        #expect(AXProbe.contains("Actions for Nova", in: host))
        #expect(owner.calls.map(\.operation) == [.getAgentFloor, .getAgentFloor, .getAgentFloor])
    }

    private func snapshot(
        name: String = "Atlas", state: String = "idle", disabled: Bool = false, extraSeats: Int = 0,
        offline: Bool = false
    ) throws -> AgentFloor {
        func card(_ id: UUID, _ name: String, _ state: String) -> String {
            """
            {"seat":{"id":"\(id)","name":"\(name)","provider":"codex","role":"general","enabled":true,
             "paused":\(state == "paused"),"wanted_running":false,"permissions":{"work":true,"deliver":true,"create":true},
             "last_polled_at":"2026-12-01T08:12:00Z",
             "present":\(state != "not_connected" && !(id == AgentFixtures.reviewerID && offline))},
             "state":"\(state)","more_items":0}
            """
        }
        var cards = [card(AgentFixtures.builderID, name, "idle")]
        let nova = AgentFixtures.reviewerID
        if !disabled { cards.append(card(nova, "Nova", state)) }
        cards += (0..<extraSeats).map { card(UUID(), "Agent \($0)", "idle") }
        let hasOtherState = !disabled && state != "idle"
        let idle = cards.count - (hasOtherState ? 1 : 0)
        let other = hasOtherState ? ",{\"state\":\"\(state)\",\"count\":1}" : ""
        let turnedOff = disabled ? "{\"id\":\"\(nova)\",\"name\":\"Nova\"}" : ""
        return try LeverageJSON.decoder().decode(AgentFloor.self, from: Data("""
            {"cards":[\(cards.joined(separator: ","))],"disabled_seats":[\(turnedOff)],
             "counts":[{"state":"idle","count":\(idle)}\(other)],"reported_spend":14.62,"done":6,"as_of":"2026-12-01T08:15:00Z"}
            """.utf8))
    }
}
