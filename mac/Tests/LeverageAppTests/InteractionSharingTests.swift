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
    @Test func defaultOnChoicesAreLocalToOneOwnerAndWithdrawImmediately() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let owner = UUID()
        let parent = SessionGate()
        func make(_ account: UUID) -> InteractionSharing {
            InteractionSharing(account: account, parent: parent, defaults: defaults) { _, _ in .discard }
        }
        let sharing = make(owner)
        #expect(sharing.enabled && sharing.movement)
        let old = try #require(sharing.recorder)
        sharing.setMovement(false)
        #expect(sharing.recorder !== old)
        #expect(!make(owner).movement)
        #expect(make(UUID()).movement)
        sharing.setEnabled(false)
        #expect(!sharing.enabled && !sharing.movement)
        #expect(sharing.recorder == nil)
        sharing.setMovement(true)
        #expect(!sharing.movement)
        sharing.setEnabled(true)
        #expect(!sharing.movement)
        sharing.setMovement(true)
        #expect(sharing.movement)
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

    @Test func screenshotsStartOffAndFollowOnlyTheirOwnSavedSwitch() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let owner = UUID()
        let parent = SessionGate()
        func make(_ account: UUID) -> InteractionSharing {
            InteractionSharing(account: account, parent: parent, defaults: defaults) { _, _ in .discard }
        }
        // An earlier opt-in to sharing never turns pictures on.
        defaults.set(true, forKey: "leverage.interactions.v1." + owner.uuidString)
        defaults.set(true, forKey: "leverage.interactions.macinteractionkit.v1." + owner.uuidString)
        let sharing = make(owner)
        #expect(sharing.enabled && sharing.movement && !sharing.screenshots)
        #expect(try #require(sharing.recorder).frames == nil)
        let old = try #require(sharing.recorder)
        sharing.setScreenshots(true)
        #expect(sharing.screenshots && sharing.movement)
        #expect(sharing.recorder !== old)
        #expect(try #require(sharing.recorder).frames != nil)
        #expect(make(owner).screenshots)
        #expect(!make(UUID()).screenshots)
        sharing.setMovement(false)
        #expect(sharing.screenshots && !sharing.movement)
        sharing.setEnabled(false)
        #expect(!sharing.screenshots && sharing.recorder == nil)
        sharing.setScreenshots(false)
        sharing.setEnabled(true)
        #expect(sharing.screenshots && !sharing.movement)
        sharing.setScreenshots(false)
        #expect(!sharing.screenshots)
        #expect(try #require(sharing.recorder).frames == nil)
        #expect(!make(owner).screenshots)
        sharing.end()
        sharing.setScreenshots(true)
        #expect(!sharing.screenshots && sharing.recorder == nil)
    }

    @Test func priorAccountAndHostedOptOutsSurviveUpgrade() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let owner = UUID()
        let previous = "leverage.interactions.v1." + owner.uuidString
        let hosted = "leverage.interactions.macinteractionkit.v1." + owner.uuidString
        func make() -> InteractionSharing {
            InteractionSharing(account: owner, parent: SessionGate(), defaults: defaults) { _, _ in .discard }
        }
        defaults.set(false, forKey: previous)
        let sharing = make()
        #expect(!sharing.enabled && !sharing.movement)
        #expect(sharing.recorder == nil)
        defaults.set(false, forKey: previous + ".movement")
        sharing.setEnabled(true)
        #expect(sharing.enabled && !sharing.movement)
        sharing.setMovement(true)
        #expect(make().enabled && make().movement)
        defaults.set(false, forKey: hosted)
        defaults.set(true, forKey: previous)
        #expect(!make().enabled)
        #expect(make().recorder == nil)
        defaults.set(true, forKey: hosted)
        defaults.set(false, forKey: hosted + ".movement")
        #expect(make().enabled && !make().movement)
        let closed = SessionGate()
        closed.close()
        let signedOut = InteractionSharing(account: UUID(), parent: closed, defaults: defaults) { _, _ in .discard }
        #expect(!signedOut.enabled)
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

    @Test func rejectedBatchAndNormalQuitPreserveTheOrderedStream() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let received = Locked<[Interaction]>([])
        let posts = Locked(0)
        let sharing = InteractionSharing(account: UUID(), parent: SessionGate(), defaults: defaults) { body, _ in
            let attempt = posts.update { $0 += 1; return $0 }
            if attempt == 1 { return .invalidBatch }
            guard let rows = try? JSONDecoder().decode([String: [Interaction]].self, from: body)["events"] else {
                Issue.record("Expected a hosted interaction batch")
                return .discard
            }
            try? await Task.sleep(for: .milliseconds(20))
            received.update { $0.append(contentsOf: rows) }
            return .accepted
        }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 300, height: 180),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: Color.clear.recordInteractions(
            sharing.recorder, section: Navigator.RulesTab.rules,
            enabled: sharing.enabled, movement: sharing.movement))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        for _ in 0..<9 { sharing.recorder?.outcome("task.saved") }
        sharing.finish()
        await sharing.waitForDelivery(until: .now + .seconds(3))
        let rows = received.value
        #expect(posts.value == 3)
        #expect(rows.map(\.sequence) == Array(1...11))
        #expect(rows.filter { $0.kind == .outcome }.count == 9)
        #expect(rows.last?.kind == .sectionLeft)
        #expect(rows.last?.keyWindowMS != nil)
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

    @Test func projectsReplayIncludesControlGeometryWithPointerMovementOff() async throws {
        struct LayoutEvent: Decodable {
            struct Node: Decodable {
                let id: String?
                let role: String
                let rect: [Int]
            }

            let kind: String
            let section: String
            let viewport: CGSize?
            let nodes: [Node]?
        }

        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let account = UUID()
        defaults.set(false, forKey: "leverage.interactions.v1.\(account.uuidString).movement")
        let uploadedLayout = Locked<LayoutEvent?>(nil)
        let sharing = InteractionSharing(account: account, parent: SessionGate(), defaults: defaults) { body, _ in
            guard let events = try? JSONDecoder().decode([String: [LayoutEvent]].self, from: body)["events"] else {
                Issue.record("Expected a hosted interaction batch")
                return .discard
            }
            #expect(!String(decoding: body, as: UTF8.self).contains("Private project name"))
            if let layout = events.first(where: {
                $0.kind == "layout" && $0.nodes?.contains { $0.id == "project.new" } == true
            }) {
                uploadedLayout.update { $0 = layout }
            }
            return .accepted
        }
        defer { sharing.end() }
        #expect(sharing.enabled && !sharing.movement)

        let owner = FakeOwnerAPI()
        let project = Project(id: UUID(), name: "Private project name", goal: "", budget: nil, briefVersion: 0)
        owner.script { $0.listProjects = { ProjectsList(projects: [project]) } }
        let model = ProjectsModel(api: owner)
        await model.load()

        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setFrameOrigin(NSPoint(x: -50_000, y: -50_000))
        window.orderInWithoutAnimation()
        let host = NSHostingView(rootView: ProjectsContent(model: model).recordInteractions(
            sharing.recorder, section: Navigator.Place.projects,
            enabled: sharing.enabled, movement: sharing.movement))
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        let deadline = ContinuousClock.now + Patience.scaled(.seconds(8))
        while uploadedLayout.value == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let layout = try #require(uploadedLayout.value)
        let control = try #require(layout.nodes?.first { $0.id == "project.new" })
        #expect(layout.section == "projects")
        let viewport = try #require(layout.viewport)
        #expect(viewport == host.bounds.size)
        #expect(["AXButton", "control"].contains(control.role))
        let rect = control.rect
        try #require(rect.count == 4)
        #expect(rect.prefix(2).allSatisfy { $0 >= 0 })
        #expect(rect.suffix(2).allSatisfy { $0 > 0 })
        #expect(CGFloat(rect[0] + rect[2]) <= viewport.width)
        #expect(CGFloat(rect[1] + rect[3]) <= viewport.height)
    }
}
