import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = LiveAppFixtures

/// The Live app card mounted in a window, its Remove app confirmation driven
/// through the accessibility tree as the owner clicks it (FR-187): SwiftUI
/// dismisses the dialog, which clears the model's removal through the
/// binding, before the button's action runs.
@MainActor
@Suite("Live app card dialog", .serialized)
struct LiveAppDialogTests {
    @Test("pressing Remove app in the mounted dialog sends the removal the owner confirmed, with its card's revision")
    func mountedConfirmSendsRemoval() async throws {
        let owner = FakeOwnerAPI()
        owner.script { $0.removeApp = { _, key in TaskScreenFixtures.plain(.removeApp, key: key) } }
        let model = LiveAppCardModel(api: owner, hosting: nil)
        await model.update(page: Fixtures.live())
        let (window, host) = ProbeWindow.host(LiveAppCardView(model: model), width: 640, height: 480)
        defer {
            window.sheets.forEach { window.endSheet($0) }
            window.contentView = nil
            window.close()
        }

        // The card's Remove app, by its VoiceOver label.
        var button: NSObject?
        let drawn = await ShellFixtures.eventually(timeout: .seconds(5)) {
            host.layoutSubtreeIfNeeded()
            button = AXProbe.control(LiveAppCopy.removeAppHint.text, in: host)
            return button != nil
        }
        try #require(drawn, "the card's Remove app is drawn")
        #expect(AXProbe.press(try #require(button)))
        let asking = await ShellFixtures.eventually(timeout: .seconds(5)) { model.isConfirmingRemove }
        try #require(asking, "Remove app asks first")
        #expect(owner.calls.isEmpty)

        // The dialog's own Remove app: SwiftUI presents it as an alert sheet whose buttons are NSButtons.
        var confirm: NSButton?
        let shown = await ShellFixtures.eventually(timeout: .seconds(5)) {
            host.layoutSubtreeIfNeeded()
            confirm = window.attachedSheet?.contentView.flatMap { Self.button(LiveAppCopy.removeApp.text, in: $0) }
            return confirm != nil
        }
        try #require(shown, "the confirmation is presented with its Remove app")
        try #require(confirm).performClick(nil)

        let sent = await ShellFixtures.eventually(timeout: .seconds(5)) {
            owner.calls.contains { $0.operation == .removeApp }
        }
        #expect(sent, "the confirmed Remove app was sent")
        let call = try #require(owner.calls.last { $0.operation == .removeApp })
        #expect(call.path == ["id": Fixtures.actionID.contractString])
        #expect(call.body == .object(["live_app_revision": .number(Double(Fixtures.revision))]))
        #expect(owner.calls.count == 1)
        #expect(!model.isConfirmingRemove)
        let closed = await ShellFixtures.eventually(timeout: .seconds(5)) { window.attachedSheet == nil }
        #expect(closed, "the dialog closed")
    }

    /// The button titled `title` under `view`, depth first.
    private static func button(_ title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title { return button }
        for sub in view.subviews {
            if let found = button(title, in: sub) { return found }
        }
        return nil
    }
}
