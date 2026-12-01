import AppKit
import LeverageTestSupport
import SwiftUI
import Testing
import Vision

@testable import LeverageApp
@testable import LeverageKit

@MainActor
struct SidebarUpdateTests {
    @Test("the source and public sidebar offer an update above the visible account row",
          arguments: [false, true])
    func rendersUpdateWhileAvailable(publicRelease: Bool) async throws {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let email = "o@ex.test"
        let projects = (1...40).map { Project(id: UUID(), name: "Project \($0)", goal: "", briefVersion: 0) }
        rig.owner.script {
            $0.listProjects = { ProjectsList(projects: projects) }
            $0.credentials = { CredentialsList(credentials: [], asOfSeq: 1) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 1) }
            $0.board = { Board(tasks: [], asOfSeq: 1, reviewerSeatExists: false) }
            $0.ownerIdentity = { OwnerSessionIdentity(emailAddress: email, asOfSeq: 1) }
        }
        let owner = rig.owner
        let installedID = "00000000-0000-4000-8000-000000000001"
        let update = ReleaseUpdate(
            buildID: "00000000-0000-4000-8000-000000000002", version: "0.2.0", tag: "v0.2.0-beta.1", sequence: 2
        )
        let published = Locked<ReleaseUpdate?>(update)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate: ReleaseGate? = publicRelease ? ReleaseGate(buildID: installedID, folder: folder, fetch: {
            let revision = published.value == nil ? 2 : 1
            let approved = published.value == nil ? "null" : #""\#(update.buildID)""#
            return Data("""
            {"format":1,"revision":\(revision),"minimum_safe_sequence":1,"latest_approved":\(approved),"builds":[
              {"id":"\(installedID)","sequence":1,"version":"0.1.0","status":"approved","tag":"v0.1.0"},
              {"id":"\(update.buildID)","sequence":2,"version":"\(update.version)","status":"approved","tag":"\(update.tag)"}
            ]}
            """.utf8)
        }) : nil
        let runtime = FakeAppRuntime(releaseGate: gate)
        runtime.fakeSetupProgress.stored.value = .skipped
        runtime.fakeHelper.afterStart.value = .stoppedTrying
        runtime.fakeHelper.current.value = .stoppedTrying
        let model = AppModel(runtime: runtime, makeOwnerAPI: { _, _ in owner }, sourceUpdate: { published.value })
        try runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        await model.start()
        let context = try #require(model.screens)
        await context.loadOwnerIdentity()
        await context.setup.load()
        await context.health.refresh()
        let projectWatch = Task { await context.watchProjects() }
        defer { projectWatch.cancel() }
        try #require(await ShellFixtures.eventually { context.paneProjects.count == projects.count })
        #expect(context.setup.presentation == .checklist)
        #expect(context.health.status == .agentsStopped)
        #expect(context.ownerEmail == email)
        if !publicRelease { #expect(await model.refreshUpdate() == update) }
        #expect(model.availableUpdate == update)

        let sidebar = SidePane(context: context, settingsAreOpen: false, signOut: model.signOut)
            .environment(model)
            // The read-only accessibility value has a writable SwiftUI test seam.
            .environment(\._accessibilityReduceMotion, true)
            .environment(\.colorScheme, .light)
        let withUpdate = try render(sidebar)
        #expect(withUpdate.labels.keys.contains { $0.contains(SetupChecklistCopy.sidePaneTitle.text) })
        // The stopped-helper sentence occupies two lines at sidebar width.
        let healthTop = try #require(withUpdate.labels["Agents are not running"])
        let healthBottom = try #require(withUpdate.labels["on this Mac"])
        let retry = try #require(withUpdate.labels[ShellCopy.tryAgain.text])
        #expect(retry.maxY < healthBottom.minY && healthBottom.maxY < healthTop.minY)
        let row = try #require(withUpdate.labels[ShellCopy.updateApp.text])
        let accountLabel = context.subscription.rowLine.text
        let account = try #require(withUpdate.labels[accountLabel])
        #expect(account.maxY < row.minY && row.maxY < retry.minY)
        #expect(row.midY < 0.5)

        // Both sides of the label are still filled with the button's static blue
        // highlight when Reduce Motion disables the moving overlay.
        for fraction in [0.15, 0.85] {
            let x = Int(Double(withUpdate.image.pixelsWide) * fraction)
            let y = Int((1 - row.midY) * Double(withUpdate.image.pixelsHigh))
            let color = try #require(withUpdate.image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            #expect(color.blueComponent > 0.7 && color.blueComponent - color.redComponent > 0.4)
        }

        published.value = nil
        #expect(await model.refreshUpdate() == nil)
        #expect(model.phase == .ready)
        let withoutUpdate = try render(sidebar)
        #expect(withoutUpdate.labels[ShellCopy.updateApp.text] == nil)
        #expect(withoutUpdate.labels[accountLabel] != nil)
        await model.prepareToQuit()
    }

    private func render(_ sidebar: some View) throws -> (image: NSBitmapImageRep, labels: [String: CGRect]) {
        _ = NSApplication.shared
        let size = NSSize(width: Tokens.sidePaneWidth, height: Tokens.minimumWindowHeight - 2 * Tokens.Spacing.window)
        let host = NSHostingView(rootView: sidebar.frame(width: size.width, height: size.height).background(.white))
        host.frame.size = size
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 3), pixelsHigh: Int(size.height * 3),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: try #require(bitmap.cgImage)).perform([request])
        var labels: [String: CGRect] = [:]
        for observation in try #require(request.results) {
            if let text = observation.topCandidates(1).first?.string {
                labels[text] = observation.boundingBox
            }
        }
        return (bitmap, labels)
    }
}
