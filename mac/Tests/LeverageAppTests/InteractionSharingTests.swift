import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import MacInteractionKit
import SwiftUI
import Testing

@testable import LeverageApp

@MainActor
@Suite("Optional Mac interaction sharing (FR-225)")
struct InteractionSharingTests {
    @Test func consentIsLocalToOneOwnerAndWithdrawsImmediately() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let owner = UUID()
        let parent = SessionGate()
        func make(_ account: UUID) -> InteractionSharing {
            InteractionSharing(account: account, parent: parent, defaults: defaults) { _, _ in .discard }
        }
        let sharing = make(owner)
        #expect(!sharing.enabled && !sharing.movement)
        #expect(sharing.recorder == nil)
        sharing.setMovement(true)
        #expect(!sharing.movement)
        sharing.setEnabled(true)
        let old = try #require(sharing.recorder)
        #expect(!sharing.movement)
        sharing.setMovement(true)
        #expect(sharing.recorder !== old)
        #expect(!make(UUID()).enabled)
        sharing.end()
        #expect(sharing.recorder == nil)
        sharing.setEnabled(true)
        #expect(sharing.recorder == nil)
        let reopened = make(owner)
        #expect(reopened.enabled && reopened.movement)
        reopened.setEnabled(false)
        #expect(parent.isOpen)
        #expect(reopened.recorder == nil)
        #expect(!make(owner).movement && !make(owner).enabled)
        parent.close()
        reopened.setEnabled(true)
        #expect(reopened.recorder == nil)
    }

    @Test func accountServiceConsentDoesNotAuthorizeTheDashboard() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let owner = UUID()
        let previous = "leverage.interactions.v1." + owner.uuidString
        defaults.set(true, forKey: previous)
        defaults.set(true, forKey: previous + ".movement")
        let sharing = InteractionSharing(account: owner, parent: SessionGate(), defaults: defaults) { _, _ in
            Issue.record("A previous choice authorized a new destination")
            return .discard
        }
        #expect(!sharing.enabled)
        #expect(!sharing.movement)
        #expect(sharing.recorder == nil)
        #expect(AccountSettingsCopy.shareSummary.text.contains("MacInteractionKit"))
    }

    @Test func restrictCaptureToReviewedPlaces() {
        let allowed = Navigator.Place.allCases.filter(\.allowsInteractionSharing).map(\.rawValue)
        #expect(allowed == ["board", "needsYou", "chat", "decided", "activity", "agents",
                            "handoff", "imaginarium", "rules", "projects"])
    }

    @Test func sectionsFollowTheThreeRulesTabsAndExcludePrivatePlaces() {
        let navigator = Navigator()
        #expect(navigator.interactionSection.rawValue == "board")
        navigator.show(.rules)
        #expect(navigator.interactionSection.rawValue == "rules")
        navigator.rulesTab = .workspaceSettings
        #expect(navigator.interactionSection.rawValue == "workspaceSettings")
        navigator.rulesTab = .analytics
        #expect(navigator.interactionSection.rawValue == "analytics")
        navigator.show(.activity)
        #expect(navigator.interactionSection.rawValue == "activity")
        navigator.show(.rules)
        #expect(navigator.interactionSection.rawValue == "rules")
        let scope = Navigator.InteractionSection.allCases.map(\.rawValue)
        let allowed = Navigator.Place.allCases.filter(\.allowsInteractionSharing).map(\.rawValue)
        #expect(scope.sorted() == (allowed + ["workspaceSettings", "analytics"]).sorted())
    }

    @Test func inlineSignInPausesBothPlacesThatDisplayCodes() {
        let runtime = FakeAppRuntime()
        let owner = FakeOwnerAPI()
        let context = ScreenContext(
            owner: owner, feed: EventFeed(owner: owner),
            health: HealthLineModel(owner: owner, helper: runtime.helper), runtime: runtime)
        let waiting = UUID()
        for place in [Navigator.Place.needsYou, .agents] {
            context.navigator.show(place)
            #expect(context.allowsInteractionSharing)
            context.needsYou.signInCodeWaiting.insert(waiting)
            #expect(!context.allowsInteractionSharing)
            context.needsYou.signInCodeWaiting.remove(waiting)
            #expect(context.allowsInteractionSharing)
        }
    }

    @Test func approvedWindowFlushesOnlyTheConsentedRecording() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let sent = Locked<[Data]>([])
        let sharing = InteractionSharing(account: UUID(), parent: SessionGate(), defaults: defaults) { body, _ in
            sent.update { $0.append(body) }
            return .accepted
        }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 300, height: 180),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func mount() {
            let host = NSHostingView(rootView: Button("Private task subject") {}
                .interactionID("task.add")
                .recordInteractions(sharing.recorder, section: Navigator.Place.board, enabled: sharing.enabled))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
        }
        sharing.setEnabled(true)
        mount()
        sharing.recorder?.outcome("task.failed")
        sharing.setEnabled(false)
        sharing.setEnabled(true)
        mount()
        sharing.recorder?.outcome("task.saved")
        sharing.finish()
        let deadline = ContinuousClock.now + .seconds(3)
        while sent.value.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let data = try #require(sent.value.first)
        #expect(sent.value.count == 1)
        #expect(!String(decoding: data, as: UTF8.self).contains("Private task subject"))
        let envelope = try JSONDecoder().decode([String: [Interaction]].self, from: data)
        #expect(Array(envelope.keys) == ["events"])
        let events = try #require(envelope["events"])
        #expect(events.allSatisfy { $0.app == "leverage" && $0.section == "board" && $0.schema == 1 })
        #expect(events.first?.catalog == Navigator.Place.allCases.map(\.rawValue).sorted())
        #expect(events.filter { $0.kind == .outcome }.compactMap(\.control) == ["task.saved"])
        #expect(events.last?.kind == .sectionLeft)
        #expect(events.last?.activeMS != nil)
        #expect(Set(events.map(\.recording)).count == 1)
    }
}
