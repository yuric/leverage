import Foundation
import LeverageKit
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

    @Test func restrictCaptureToReviewedPlaces() {
        let allowed = Navigator.Place.allCases.filter(\.allowsInteractionSharing).map(\.rawValue)
        #expect(allowed == ["board", "needsYou", "chat", "decided", "activity", "agents",
                            "handoff", "imaginarium", "rules", "projects"])
    }
}
