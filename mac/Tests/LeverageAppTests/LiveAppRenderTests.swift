import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = LiveAppFixtures

/// The Live app card draws in each of its states, light and dark (FR-181).
/// Clicks and VoiceOver need a person; the labels are checked in the model's tests.
@MainActor
@Suite("Live app card render")
struct LiveAppRenderTests {
    private func render(_ view: some View, scheme: ColorScheme) -> NSImage? {
        let renderer = ImageRenderer(
            content: view.frame(width: 640).environment(\.colorScheme, scheme).background(Color.white))
        renderer.scale = 1
        return renderer.nsImage
    }

    private func drawsSomething(_ image: NSImage?) -> Bool {
        guard let image, image.size.width > 0, image.size.height > 0,
              let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.bitmapData
        else { return false }
        let pixel = max(1, bitmap.bitsPerPixel / 8)
        for row in 0..<bitmap.pixelsHigh {
            let line = data + row * bitmap.bytesPerRow
            for column in 0..<bitmap.pixelsWide {
                let at = line + column * pixel
                for byte in 0..<pixel where at[byte] != data[byte] { return true }
            }
        }
        return false
    }

    @Test("every state of the card draws, light and dark")
    func everyState() async throws {
        let cases: [(String, TaskPage, HostedApp?)] = [
            ("not started", Fixtures.notStarted, nil),
            ("snapshot", Fixtures.snapshot, nil),
            ("snapshot failed", Fixtures.snapshotFailed(.workReferenceNotAFolder), nil),
            ("build not possible", Fixtures.buildUnavailable(.dockerNotRunning), nil),
            ("building", Fixtures.building, nil),
            ("waiting for approval", Fixtures.waitingForApproval, nil),
            ("uploading", Fixtures.uploading, nil),
            ("deploying", Fixtures.deploying(.healthCheck), nil),
            ("failed before start", Fixtures.stopped(.manifestInvalid), nil),
            ("failed after start", Fixtures.deployFailed(.healthCheckFailed), nil),
            ("live and private, with its QR code", Fixtures.live(), nil),
            ("shared", Fixtures.live(shared: true), nil),
            ("live, no address", Fixtures.live(address: nil), nil),
            ("database full", Fixtures.live(), Fixtures.app(databaseFull: true)),
            ("live, nothing offered", Fixtures.live(shareOffered: false, removeOffered: false), nil),
            ("removed", Fixtures.removed, nil),
            ("waived, teardown failed", Fixtures.waivedTeardownFailed, nil),
            ("cancelled, teardown failed", Fixtures.cancelledTeardownFailed, nil),
            ("waived", Fixtures.waived, nil),
            ("cancelled", Fixtures.cancelled, nil),
            ("unknown", Fixtures.unknown, nil),
        ]
        for (name, page, app) in cases {
            let hosting = app.map { FakeHosting(.success($0)) }
            let model = LiveAppCardModel(api: FakeOwnerAPI(), hosting: hosting)
            await model.update(page: page)
            try #require(model.card != nil, "\(name)")
            for scheme in [ColorScheme.light, .dark] {
                #expect(drawsSomething(render(LiveAppCardView(model: model), scheme: scheme)), "\(name), \(scheme)")
            }
        }
    }

    @Test("the QR code of a live app's address is an image, and none is made from nothing")
    func qrCode() {
        #expect(LiveAppQRCode.image(for: Fixtures.address) != nil)
        #expect(LiveAppQRCode.image(for: "") == nil)
    }

    @Test("the task page draws with the card on it")
    func onTaskPage() async {
        let owner = FakeOwnerAPI()
        owner.script { $0.task = { _ in Fixtures.live(shared: true) } }
        let model = TaskPageModel(taskID: Fixtures.taskID, api: owner, noteRead: { _ in })
        await model.load()
        #expect(model.liveApp.card != nil)
        for scheme in [ColorScheme.light, .dark] {
            #expect(drawsSomething(render(TaskPageBody(model: model), scheme: scheme)))
        }
    }
}
