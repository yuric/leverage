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

        let sidebar = SidePane(context: context, settingsAreOpen: false, signOut: { await model.signOut() })
            .environment(model)
            // The read-only accessibility value has a writable SwiftUI test seam.
            .environment(\._accessibilityReduceMotion, true)
            .environment(\.colorScheme, .light)
        let withUpdate = try render(sidebar)
        #expect(withUpdate.labels.keys.contains { $0.contains(SetupChecklistCopy.sidePaneTitle.text) })
        let retry = try #require(withUpdate.labels[ShellCopy.tryAgain.text])
        let row = try #require(withUpdate.labels[ShellCopy.updateApp.text])
        let accountLabel = context.subscription.rowLine.text
        let account = try #require(withUpdate.labels[accountLabel])
        #expect(account.maxY < row.minY && row.maxY < retry.minY)
        #expect(row.midY < 0.5)

        // The static sheen stays visible without motion, while the blue button
        // remains filled at both edges.
        for fraction in [0.15, 0.85] {
            let x = Int(Double(withUpdate.image.pixelsWide) * fraction)
            let y = Int((1 - row.midY) * Double(withUpdate.image.pixelsHigh))
            let color = try #require(withUpdate.image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            #expect(color.blueComponent > 0.7 && color.blueComponent - color.redComponent > 0.4)
        }
        let sheenY = Int((1 - row.midY) * Double(withUpdate.image.pixelsHigh))
        let sheenBrightness = try #require(withUpdate.image.colorAt(
            x: Int(Double(withUpdate.image.pixelsWide) * 0.84), y: sheenY
        )?.usingColorSpace(.sRGB)).brightness
        let nearbyBrightness = try #require(withUpdate.image.colorAt(
            x: Int(Double(withUpdate.image.pixelsWide) * 0.15), y: sheenY
        )?.usingColorSpace(.sRGB)).brightness
        #expect(sheenBrightness > nearbyBrightness + 0.08)

        // Check the first window height that switches back to fixed tabs.
        let boundary = try render(sidebar, height: 720)
        let boundaryUpdate = try #require(boundary.labels[ShellCopy.updateApp.text])
        let boundaryAccount = try #require(boundary.labels[accountLabel])
        let boundaryRetry = try #require(boundary.labels[ShellCopy.tryAgain.text])
        #expect(boundaryAccount.maxY < boundaryUpdate.minY && boundaryUpdate.maxY < boundaryRetry.minY)
        #expect(boundaryAccount.minY > 0)
        #expect(boundary.labels.keys.contains { $0.contains(SetupChecklistCopy.sidePaneTitle.text) })

        // With many projects, scrolling the project list must leave the app
        // name, the Task board tab and setup spotlight tabs in place.
        let tall = try render(sidebar, height: 900)
        let fixedLabels = [ShellCopy.appName.text, ShellCopy.tabBoard.text,
                           ShellCopy.tabAgents.text, ShellCopy.tabCredentials.text]
        let beforeScroll = try Dictionary(uniqueKeysWithValues: fixedLabels.map { label in
            (label, try #require(recognizedFrame(containing: label, in: tall.labels)))
        })
        let scrolls = scrollViews(in: tall.host)
        let projectScroll = try #require(scrolls.max { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) })
        let documentHeight = try #require(projectScroll.documentView).bounds.height
        let viewportHeight = projectScroll.contentView.bounds.height
        #expect(documentHeight > viewportHeight)
        projectScroll.contentView.scroll(to: NSPoint(x: 0, y: documentHeight - viewportHeight))
        projectScroll.reflectScrolledClipView(projectScroll.contentView)
        tall.window.contentView?.layoutSubtreeIfNeeded()
        tall.host.layoutSubtreeIfNeeded()
        let afterScroll = try capture(tall.host, size: tall.size)
        for label in fixedLabels {
            let after = try #require(recognizedFrame(containing: label, in: afterScroll.labels))
            let before = try #require(beforeScroll[label])
            #expect(abs(after.midY - before.midY) < 0.01)
        }
        #expect(recognizedFrame(containing: "Project 40", in: afterScroll.labels) != nil)

        published.value = nil
        #expect(await model.refreshUpdate() == nil)
        #expect(model.phase == .ready)
        let withoutUpdate = try render(sidebar)
        #expect(withoutUpdate.labels[ShellCopy.updateApp.text] == nil)
        #expect(withoutUpdate.labels[accountLabel] != nil)
        await model.prepareToQuit()
    }

    @Test func publicCheckThatFinishesAfterSignOutCannotRestoreAnOffer() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let refreshStarted = AsyncStream<Void>.makeStream()
        let finishRefresh = AsyncStream<Void>.makeStream()
        let build = "00000000-0000-4000-8000-000000000001"
        let newer = "00000000-0000-4000-8000-000000000002"
        var reads = 0
        let gate = ReleaseGate(buildID: build, folder: dir, fetch: {
            reads += 1
            if reads > 1 {
                refreshStarted.continuation.finish()
                for await _ in finishRefresh.stream {}
            }
            let latest = reads == 1 ? "null" : #""\#(newer)""#
            return Data("""
            {"format":1,"revision":\(reads),"minimum_safe_sequence":1,"latest_approved":\(latest),"builds":[
              {"id":"\(build)","sequence":1,"version":"0.1.0","status":"approved","tag":"v0.1.0"},
              {"id":"\(newer)","sequence":2,"version":"0.2.0","status":"approved","tag":"v0.2.0"}
            ]}
            """.utf8)
        })
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let owner = rig.owner
        let runtime = FakeAppRuntime(releaseGate: gate)
        try runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        let app = AppModel(runtime: runtime, makeOwnerAPI: { _, _ in owner })
        await app.start()
        #expect(app.phase == .ready)
        let check = Task { await app.refreshUpdate() }
        for await _ in refreshStarted.stream {}
        await app.signOut()
        finishRefresh.continuation.finish()
        #expect(await check.value == nil)
        #expect(app.phase == .signIn)
        #expect(app.availableUpdate == nil)
    }

    @Test func sourceActivationIsThrottledButExplicitRefreshRechecks() async throws {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let owner = rig.owner
        let update = ReleaseUpdate(buildID: "new-build", version: "0.2.0", tag: "v0.2.0", sequence: 2)
        let reads = Locked(0)
        let app = AppModel(runtime: rig.runtime, makeOwnerAPI: { _, _ in owner }, sourceUpdate: {
            reads.update { $0 += 1 }
            return reads.value == 1 ? update : nil
        })
        try rig.runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        await app.start()
        #expect(await app.refreshUpdate(forceSourceCheck: false) == update)
        #expect(await app.refreshUpdate(forceSourceCheck: false) == update)
        #expect(reads.value == 1)
        #expect(await app.refreshUpdate() == nil)
        #expect(reads.value == 2)
        #expect(await app.refreshUpdate(forceSourceCheck: false) == nil)
        #expect(reads.value == 2)

        await app.signOut()
        let signIn = try #require(app.signIn)
        signIn.email = ShellFixtures.madeUpEmail
        signIn.password = ShellFixtures.madeUpPassword
        await signIn.submit()
        #expect(app.phase == .ready)
        #expect(await app.refreshUpdate(forceSourceCheck: false) == nil)
        #expect(reads.value == 3)
        await app.prepareToQuit()
    }

    @Test func aSourceTimeoutKeepsUpdateAppVisibleAndChoosingItAgainChecksAfresh() async throws {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let owner = rig.owner
        let update = ReleaseUpdate(buildID: "new-build", version: "0.2.0", tag: "v0.2.0", sequence: 2)
        let reply = Locked<Result<ReleaseUpdate?, URLError>>(.success(update))
        let reads = Locked(0)
        let opened = Locked<[URL]>([])
        let installer = AppUpdateInstaller(installation: { .failure(.sourceBuild) },
                                           openDownload: { opened.value.append($0); return true })
        let app = AppModel(runtime: rig.runtime, makeOwnerAPI: { _, _ in owner },
                           sourceUpdate: { reads.update { $0 += 1 }; return try reply.value.get() }, installer: installer)
        try rig.runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        await app.start()
        // The window's check shows Update App: the side pane shows it while availableUpdate is set.
        #expect(await app.refreshUpdate(forceSourceCheck: false) == update)
        #expect(app.availableUpdate == update)
        // The owner chooses it and the manifest times out: could not check, not gone.
        reply.value = .failure(URLError(.timedOut))
        let outcome = await app.activateUpdate(update)
        #expect(outcome == .couldNotCheck)
        #expect(outcome.notice == .updateFeedUnreachable)
        #expect(opened.value.isEmpty)
        // Update App is still there, also after the window becomes active again.
        #expect(app.availableUpdate == update)
        #expect(await app.refreshUpdate(forceSourceCheck: false) == update)
        #expect(app.availableUpdate == update)
        // Choosing it again checks afresh, despite the six-hour wait, and opens the download.
        reply.value = .success(update)
        let before = reads.value
        #expect(await app.activateUpdate(update) == .openedInBrowser(.sourceBuild))
        #expect(reads.value == before + 1)
        #expect(opened.value == [ReleaseGate.downloadURL])
        // A check that reads no offer is a withdrawal, and Update App goes.
        reply.value = .success(nil)
        #expect(await app.activateUpdate(update) == .unavailable)
        #expect(app.availableUpdate == nil)
        #expect(opened.value == [ReleaseGate.downloadURL])
        await app.prepareToQuit()
    }

    @Test func aManifestTimeoutIsUnknownNotWithdrawn() async throws {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let owner = rig.owner
        let installedID = "00000000-0000-4000-8000-000000000001"
        let update = ReleaseUpdate(buildID: "00000000-0000-4000-8000-000000000002", version: "0.2.0",
                                   tag: "v0.2.0-beta.1", sequence: 2)
        let reachable = Locked(true)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = ReleaseGate(buildID: installedID, folder: folder, fetch: {
            guard reachable.value else { throw URLError(.timedOut) }
            return Data("""
            {"format":1,"revision":1,"minimum_safe_sequence":1,"latest_approved":"\(update.buildID)","builds":[
              {"id":"\(installedID)","sequence":1,"version":"0.1.0","status":"approved","tag":"v0.1.0"},
              {"id":"\(update.buildID)","sequence":2,"version":"\(update.version)","status":"approved","tag":"\(update.tag)"}
            ]}
            """.utf8)
        })
        let runtime = FakeAppRuntime(releaseGate: gate)
        let opened = Locked<[URL]>([])
        let installer = AppUpdateInstaller(installation: { .failure(.sourceBuild) },
                                           openDownload: { opened.value.append($0); return true })
        let model = AppModel(runtime: runtime, makeOwnerAPI: { _, _ in owner }, installer: installer)
        try runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        await model.start()
        #expect(model.availableUpdate == update)
        #expect(await model.currentOffer() == .offered(update))
        reachable.value = false
        #expect(await model.activateUpdate(update) == .couldNotCheck)
        #expect(opened.value.isEmpty)
        await model.prepareToQuit()
    }

    @Test func cancelledFirstVisibilityCheckIsRetriedOnNextActivation() async throws {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let owner = rig.owner
        let update = ReleaseUpdate(buildID: "new-build", version: "0.2.0", tag: "v0.2.0", sequence: 2)
        let started = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        let reads = Locked(0)
        let app = AppModel(runtime: rig.runtime, makeOwnerAPI: { _, _ in owner }, sourceUpdate: {
            reads.update { $0 += 1 }
            if reads.value == 1 {
                started.continuation.finish()
                for await _ in finish.stream {}
                return nil
            }
            return update
        })
        try rig.runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        await app.start()
        let firstActivation = Task { await app.watchSourceUpdates() }
        for await _ in started.stream {}
        firstActivation.cancel()
        finish.continuation.finish()
        await firstActivation.value
        #expect(app.availableUpdate == nil)
        #expect(await app.refreshUpdate(forceSourceCheck: false) == update)
        #expect(reads.value == 2)
        await app.prepareToQuit()
    }

    private struct RenderedSidebar {
        let window: NSWindow
        let host: NSHostingView<AnyView>
        let size: NSSize
        let image: NSBitmapImageRep
        let labels: [String: CGRect]
    }

    private func render(_ sidebar: some View, height: CGFloat = Tokens.minimumWindowHeight - 2 * Tokens.Spacing.window)
        throws -> RenderedSidebar {
        _ = NSApplication.shared
        let size = NSSize(width: Tokens.sidePaneWidth, height: height)
        let host = NSHostingView(rootView: AnyView(sidebar.frame(width: size.width, height: size.height).background(.white)))
        host.frame.size = size
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.contentView = host
        window.contentView?.layoutSubtreeIfNeeded()
        host.layoutSubtreeIfNeeded()
        let captured = try capture(host, size: size)
        return RenderedSidebar(window: window, host: host, size: size, image: captured.image, labels: captured.labels)
    }

    private func capture(_ host: NSView, size: NSSize) throws -> (image: NSBitmapImageRep, labels: [String: CGRect]) {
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

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }

    private func recognizedFrame(containing text: String, in labels: [String: CGRect]) -> CGRect? {
        labels.first { key, _ in
            key.localizedCaseInsensitiveCompare(text) == .orderedSame ||
                (key.count >= text.count && String(key.suffix(text.count)).localizedCaseInsensitiveCompare(text) == .orderedSame)
        }?.value
    }
}

private extension NSColor {
    var brightness: CGFloat { redComponent + greenComponent + blueComponent }
}
