import Foundation
import LeverageKit
import LeverageTestSupport
import Testing
@testable import LeverageApp

@MainActor
struct AppUpdateInstallerTests {
    private let update = ReleaseUpdate(
        buildID: "e00e0000-0000-4000-8000-000000000002", version: "0.1.0", tag: "v0.1.0-beta.2",
        sequence: 2, sourceRevision: 102
    )
    private let installed = AppUpdateInstaller.Installation(
        bundleURL: URL(fileURLWithPath: "/Applications/Leverage.app"),
        buildID: "e00e0000-0000-4000-8000-000000000001", sourceRevision: 101, codeHash: Data([1])
    )

    @Test func sourceBuildOpensOnlyCanonicalDownloadAndRechecksOffer() async {
        var opened: [URL] = []
        let driver = AppUpdateInstaller(installation: { .failure(.sourceBuild) }, openDownload: { opened.append($0); return true })
        #expect(await driver.activate(update, currentOffer: { .notOffered }) == .unavailable)
        #expect(opened.isEmpty)
        // FR-001: the verified download opens at once, and the outcome carries the reason.
        #expect(await driver.activate(update, currentOffer: { .offered(update) }) == .openedInBrowser(.sourceBuild))
        #expect(opened == [ReleaseGate.downloadURL])
    }

    @Test func eachIneligibleInstallationOpensTheDownloadWithItsOwnReason() async {
        for reason in [AppUpdateInstaller.BrowserReason.sourceBuild, .notInApplications, .changedSinceLaunch] {
            var opened: [URL] = []
            let driver = AppUpdateInstaller(installation: { .failure(reason) }, openDownload: { opened.append($0); return true })
            #expect(await driver.activate(update, currentOffer: { .offered(update) }) == .openedInBrowser(reason))
            #expect(opened == [ReleaseGate.downloadURL])
        }
    }

    @Test func sourceBuildReportsAnUnopenedDownload() async {
        let driver = AppUpdateInstaller(installation: { .failure(.sourceBuild) }, openDownload: { _ in false })
        #expect(await driver.activate(update, currentOffer: { .offered(update) }) == .failed)
    }

    @Test func theSidePaneShowsTheReasonAfterTheDownloadOpenedAndTheFailureWhenItDidNot() {
        typealias Outcome = AppUpdateInstaller.Outcome
        #expect(Outcome.openedInBrowser(.sourceBuild).notice == .updateWhySourceBuild)
        #expect(Outcome.openedInBrowser(.notInApplications).notice == .updateWhyNotInApplications)
        #expect(Outcome.openedInBrowser(.changedSinceLaunch).notice == .updateWhyChangedSinceLaunch)
        #expect(Outcome.openedInBrowser(.releaseNeedsDownload).notice == .updateWhyNeedsDownload)
        #expect(Outcome.failed.notice == .updateOpenFailed)
        #expect(Outcome.bundleChangedOnDisk.notice == .updateBundleChanged)
        #expect(Outcome.unavailable.notice == .updateNoLongerAvailable)
        #expect(Outcome.couldNotCheck.notice == .updateFeedUnreachable)
        #expect(Outcome.busy.notice == .updateBusy)
        #expect(Outcome.started.notice == nil)
    }

    @Test func staleSignedBundleCannotStartOrContinueAnInstall() async {
        var onDisk = installed
        var authorize: AppUpdateInstaller.Authorization?
        let driver = AppUpdateInstaller(
            installation: { .success(onDisk) }, openDownload: { _ in false },
            startInPlace: { _, authorization in authorize = authorization; return .started }
        )
        #expect(await driver.activate(update, currentOffer: { .offered(update) }) == .started)
        #expect(await authorize?() == .confirmed)
        onDisk = AppUpdateInstaller.Installation(bundleURL: installed.bundleURL,
            buildID: installed.buildID, sourceRevision: installed.sourceRevision, codeHash: Data([2]))
        #expect(await authorize?() == .installationChanged)
        #expect(await driver.activate(update, currentOffer: { .offered(update) }) == .bundleChangedOnDisk)
    }

    @Test func inPlaceInstallUsesExactSignedReleaseURLsAndVersion() async throws {
        var target: AppUpdateInstaller.Target?
        var authorize: AppUpdateInstaller.Authorization?
        let offered = Locked<AppUpdateInstaller.OfferStatus>(.offered(update))
        let driver = AppUpdateInstaller(
            installation: { .success(installed) }, openDownload: { _ in false },
            startInPlace: { item, authorization in target = item; authorize = authorization; return .started }
        )
        #expect(await driver.activate(update, currentOffer: { offered.value }) == .started)
        let selected = try #require(target)
        let release = "https://github.com/yuric/leverage/releases/download/v0.1.0-beta.2"
        #expect(selected.feedURL.absoluteString == release + "/Leverage-appcast.xml")
        #expect(selected.assetURL.absoluteString == release + "/Leverage-macOS-arm64.dmg")
        #expect(selected.matches(version: "102", displayVersion: "0.1.0", assetURL: selected.assetURL, signedFeed: true))
        #expect(!selected.matches(version: "101", displayVersion: "0.1.0", assetURL: selected.assetURL, signedFeed: true))
        #expect(!selected.matches(version: "102", displayVersion: "0.1.1", assetURL: selected.assetURL, signedFeed: true))
        #expect(!selected.matches(version: "102", displayVersion: "0.1.0", assetURL: ReleaseGate.downloadURL, signedFeed: true))
        #expect(!selected.matches(version: "102", displayVersion: "0.1.0", assetURL: selected.assetURL, signedFeed: false))
        #expect(await authorize?() == .confirmed)
        offered.value = .notOffered
        #expect(await authorize?() == .withdrawn)
        offered.value = .unknown
        #expect(await authorize?() == .couldNotCheck)
    }

    @Test func publicBuildOffersDownloadForLegacyReleaseWithoutSourceRevision() async {
        let legacy = ReleaseUpdate(
            buildID: update.buildID, version: update.version, tag: update.tag, sequence: update.sequence
        )
        let driver = AppUpdateInstaller(installation: { .success(installed) }, openDownload: { $0 == ReleaseGate.downloadURL },
            startInPlace: { _, _ in .failed })
        #expect(await driver.activate(legacy, currentOffer: { .offered(legacy) }) == .openedInBrowser(.releaseNeedsDownload))
    }
}

#if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
import Sparkle

@MainActor
private final class FixtureFeed: NSObject, SPUUpdaterDelegate {
    var item: SUAppcastItem?
    var finished = false
    var error: Error?

    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        item = appcast.items.first
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        finished = true
        self.error = error
    }

    // Generated with the pinned Sparkle tools and a disposable key in test_sparkle_signing.py.
    static let publicKey = "Xelgjo4SeNX8o9DpUjXVze6r21P8tEhpomCnTAe0vTc="
    static let xml = """
<?xml version="1.0" standalone="yes"?><!-- sparkle-sign-warning:
IMPORTANT: This file was signed by Sparkle. Any modifications to this file requires re-signing this file with generate_appcast or sign_update! The signed signature will be embedded at the end of this file.
--><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
    <channel>
        <title>Leverage</title>
        <item>
            <title>0.1.0</title>
            <pubDate>Tue, 01 Dec 2026 15:32:54 -0700</pubDate>
            <sparkle:version>123</sparkle:version>
            <sparkle:shortVersionString>0.1.0</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
            <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
            <enclosure url="https://github.com/yuric/leverage/releases/download/v0.1.0-beta.2/Leverage-macOS-arm64.dmg" length="22482" type="application/octet-stream" sparkle:edSignature="8CS6amIKXzwzrONmthhvfbT0xrsQz9J0S/hoLtnzyWtjEiquR6sOjf4DdfavgqePofFE8ZoS65n289QX91VYBQ=="></enclosure>
        </item>
    </channel>
</rss><!-- sparkle-signatures:
edSignature: 58gLqfOqFUZQTX3tuEI3ee4NohaT1iNf8Ty0xKfgM2nvVXYMNHzpWRKWdcLzgaS/mNw2HXuG+2n8l7w0p+yiDg==
length: 1130
-->

"""

    /// The stand-in server's port, once its port file holds a whole number. A port file
    /// that exists but is still empty has not been written yet.
    /// `notWritten` runs after each look that found no port yet.
    static func port(in folder: URL, notWritten: () -> Void = {}) async -> Int? {
        let file = folder.appendingPathComponent("port")
        var port: Int?
        _ = await ShellFixtures.eventually {
            port = (try? String(contentsOf: file, encoding: .utf8)).flatMap { Int($0) }
            if port == nil { notWritten() }
            return port != nil
        }
        return port
    }

    func load(in folder: URL) async throws -> SUAppcastItem {
        let app = folder.appendingPathComponent("Test.app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let feed = folder.appendingPathComponent("test.xml")
        try Data(Self.xml.utf8).write(to: feed)
        // Sparkle accepts HTTP(S) feeds. Bind a random loopback port and serve only the fixture.
        let server = Process()
        server.currentDirectoryURL = folder
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-I", "-c", """
        import os
        from http.server import SimpleHTTPRequestHandler, HTTPServer
        from pathlib import Path
        with HTTPServer(('127.0.0.1', 0), SimpleHTTPRequestHandler) as server:
            # Write, then rename: the port file never appears empty or half written.
            Path('port.partial').write_text(str(server.server_port))
            os.replace('port.partial', 'port')
            server.serve_forever()
        """]
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }
        let port = try #require(await Self.port(in: folder))
        let info: [String: Any] = [
            "CFBundleIdentifier": "test.leverage.update." + UUID().uuidString, "CFBundleVersion": "1",
            "CFBundlePackageType": "APPL", "CFBundleName": "Leverage Test", "SUFeedURL": "http://127.0.0.1:\(port)/test.xml",
            "SUPublicEDKey": Self.publicKey, "SURequireSignedFeed": true, "SUVerifyUpdateBeforeExtraction": true,
            "SUEnableAutomaticChecks": false, "SUAllowsAutomaticUpdates": false
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let bundle = try #require(Bundle(url: app))
        let driver = SPUStandardUserDriver(hostBundle: bundle, delegate: nil)
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: self)
        try updater.start()
        // Subsequent owner checks reuse a started updater after the first cycle terminates.
        for _ in 0..<2 {
            finished = false
            item = nil
            updater.checkForUpdateInformation()
            try #require(await ShellFixtures.eventually { self.finished })
            if let error, item == nil { throw error }
            try #require(item != nil)
        }
        return try #require(item)
    }
}

@MainActor
private final class PromptDriver: FreshUpdateDriver {
    var choice: ((SPUUserUpdateChoice) -> Void)?
    override func presentReady(_ reply: @escaping (SPUUserUpdateChoice) -> Void) { choice = reply }
}

@MainActor
private final class FailureDriver: FreshUpdateDriver {
    var shown: [UpdateFailure] = []
    var choices: [Bool] = []
    /// Replaces only the modal alert: what follows the owner's choice is the real code.
    func recordAlerts() {
        alertRunner = { [unowned self] failure in
            shown.append(failure)
            return choices.isEmpty ? false : choices.removeFirst()
        }
    }
}

@MainActor
extension AppUpdateInstallerTests {
    @Test func sparkleErrorsAreToldByPhaseAndAcknowledged() {
        let driver = FailureDriver(hostBundle: .main, delegate: nil)
        driver.recordAlerts()
        let sparkle = UpdateFailure.sparkleDomain
        var acknowledged = 0
        // A bad archive signature, as Sparkle nests it (SUUpdateValidator.m:112).
        let signature = NSError(domain: sparkle, code: 4005, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: sparkle, code: 3002)])
        driver.showUpdaterError(signature, acknowledgement: { acknowledged += 1 })
        driver.showUpdateNotFoundWithError(NSError(domain: sparkle, code: 1001, userInfo: [
            SPUNoUpdateFoundReasonKey: NSNumber(value: 3)]), acknowledgement: { acknowledged += 1 })
        driver.showUpdaterError(FreshUpdateDriver.invalidRelease, acknowledgement: { acknowledged += 1 })
        // The same code, in the feed's phase and then the download's.
        let transfer = NSError(domain: sparkle, code: 2001)
        driver.showUpdaterError(transfer, acknowledgement: { acknowledged += 1 })
        driver.enterDownloadPhase()
        driver.showUpdaterError(transfer, acknowledgement: { acknowledged += 1 })
        #expect(driver.shown == [.verificationFailed, .macOSTooOld, .noLongerAvailable, .feedUnreachable, .downloadFailed])
        #expect(SPUNoUpdateFoundReasonKey == UpdateFailure.noUpdateReasonKey)
        #expect(acknowledged == 5)
    }

    /// A failure alert wired to the installer's own recheck, as Update App wires it. `offer`
    /// answers each fetch of the release record. While `holdFetch` is set, a fetch signals
    /// `fetching` and waits for `release`, so a test can act while the recheck is suspended.
    @MainActor
    private final class AlertRig {
        let driver = FailureDriver(hostBundle: .main, delegate: nil)
        let opened = Locked<[URL]>([])
        var onDisk: AppUpdateInstaller.Inspection
        var offer: AppUpdateInstaller.OfferStatus
        var opens = true
        var holdFetch = false
        let fetching = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        private var installer: AppUpdateInstaller!

        init(update: ReleaseUpdate, installed: AppUpdateInstaller.Installation) async throws {
            onDisk = .success(installed)
            offer = .offered(update)
            var authorize: AppUpdateInstaller.Authorization?
            installer = AppUpdateInstaller(
                installation: { [unowned self] in onDisk }, openDownload: { _ in false },
                startInPlace: { _, authorization in authorize = authorization; return .started })
            let currentOffer: @MainActor () async -> AppUpdateInstaller.OfferStatus = { [unowned self] in
                if holdFetch {
                    fetching.continuation.finish()
                    for await _ in release.stream {}
                }
                return offer
            }
            let started = await installer.activate(update, currentOffer: currentOffer)
            try #require(started == .started)
            driver.recordAlerts()
            driver.openDownload = { [unowned self] url in opened.value.append(url); return opens }
            driver.configure(target: try #require(AppUpdateInstaller.Target(update)), authorize: try #require(authorize))
        }
    }

    private var replaced: AppUpdateInstaller.Installation {
        AppUpdateInstaller.Installation(bundleURL: installed.bundleURL, buildID: installed.buildID,
                                        sourceRevision: 103, codeHash: Data([2]))
    }

    /// A bad archive signature in the download phase, as Sparkle nests it.
    private static let rejectedArchive = NSError(domain: UpdateFailure.sparkleDomain, code: 4005, userInfo: [
        NSUnderlyingErrorKey: NSError(domain: UpdateFailure.sparkleDomain, code: 3002)])

    enum AlertRow: String, CaseIterable, CustomStringConvertible, Sendable {
        case offerStands, offerWithdrawn, otherBuildOffered, manifestTimeout, replacedBeforeOpenDownload,
             browserRefuses
        var description: String { rawValue }
    }

    @Test("Open Download after a rejected installer: each recheck has its own follow-up", arguments: AlertRow.allCases)
    func openDownloadAfterARejectedInstaller(row: AlertRow) async throws {
        let rig = try await AlertRig(update: update, installed: installed)
        let other = ReleaseUpdate(buildID: "e00e0000-0000-4000-8000-000000000003", version: "0.1.1",
                                  tag: "v0.1.1-beta.1", sequence: 3, sourceRevision: 104)
        switch row {
        case .offerStands: break
        case .offerWithdrawn: rig.offer = .notOffered
        case .otherBuildOffered: rig.offer = .offered(other)
        case .manifestTimeout: rig.offer = .unknown
        case .replacedBeforeOpenDownload: rig.onDisk = .success(replaced)
        case .browserRefuses: rig.opens = false
        }
        // The owner chooses Open Download, and would choose it again in any follow-up alert.
        rig.driver.choices = [true, true]
        var acknowledged = false
        rig.driver.enterDownloadPhase()
        rig.driver.showUpdaterError(Self.rejectedArchive, acknowledgement: { acknowledged = true })
        let expected: (shown: [UpdateFailure], opened: [URL]) = switch row {
        // The channel's separately checked copy, never the tagged asset Sparkle rejected.
        case .offerStands: ([.verificationFailed], [ReleaseGate.downloadURL])
        case .offerWithdrawn, .otherBuildOffered: ([.verificationFailed, .noLongerAvailable], [])
        case .manifestTimeout: ([.verificationFailed, .offerUnconfirmed], [])
        case .replacedBeforeOpenDownload: ([.verificationFailed, .bundleChanged], [])
        case .browserRefuses: ([.verificationFailed, .downloadNotOpened], [ReleaseGate.downloadURL])
        }
        try #require(await ShellFixtures.eventually {
            rig.driver.shown.count == expected.shown.count && rig.opened.value.count == expected.opened.count
        })
        #expect(rig.driver.shown == expected.shown)
        #expect(rig.opened.value == expected.opened)
        #expect(acknowledged)
        // A follow-up alert only acknowledges: its owner's choice opens nothing.
        #expect(rig.driver.choices == (expected.shown.count == 2 ? [] : [true]))
    }

    @Test func theAppReplacedWhileTheOfferIsFetchedIsToldToReopen() async throws {
        let rig = try await AlertRig(update: update, installed: installed)
        rig.holdFetch = true
        rig.driver.choices = [true]
        rig.driver.showUpdaterError(NSError(domain: UpdateFailure.sparkleDomain, code: 2001), acknowledgement: {})
        for await _ in rig.fetching.stream {}
        // The offer still stands, but the app on disk is replaced during the fetch.
        rig.onDisk = .success(replaced)
        rig.release.continuation.finish()
        try #require(await ShellFixtures.eventually { rig.driver.shown.count == 2 })
        #expect(rig.driver.shown == [.feedUnreachable, .bundleChanged])
        #expect(UpdateFailure.bundleChanged.message == ShellCopy.updateBundleChanged.text)
        #expect(rig.opened.value.isEmpty)
    }

    @Test func aManifestTimeoutNeverSaysTheUpdateIsGone() async throws {
        let rig = try await AlertRig(update: update, installed: installed)
        rig.offer = .unknown
        rig.driver.choices = [true]
        rig.driver.showUpdaterError(NSError(domain: UpdateFailure.sparkleDomain, code: 2001), acknowledgement: {})
        try #require(await ShellFixtures.eventually { rig.driver.shown.count == 2 })
        #expect(rig.driver.shown == [.feedUnreachable, .offerUnconfirmed])
        #expect(UpdateFailure.offerUnconfirmed.message == ShellCopy.updateFeedUnreachable.text)
        #expect(UpdateFailure.offerUnconfirmed.message != ShellCopy.updateNoLongerAvailable.text)
        #expect(rig.opened.value.isEmpty)
    }

    @Test("every other failure that offers the download opens the confirmed build's pinned disk image", arguments: [
        (2001, UpdatePhase.feed, UpdateFailure.feedUnreachable), (1000, .feed, .feedUnreadable),
        (2001, .download, .downloadFailed), (3000, .download, .extractionFailed), (4005, .download, .installFailed),
    ])
    func everyOtherOfferedDownloadIsTheConfirmedBuildsAsset(row: (Int, UpdatePhase, UpdateFailure)) async throws {
        let rig = try await AlertRig(update: update, installed: installed)
        rig.driver.choices = [true]
        if row.1 == .download { rig.driver.enterDownloadPhase() }
        rig.driver.showUpdaterError(NSError(domain: UpdateFailure.sparkleDomain, code: row.0), acknowledgement: {})
        try #require(await ShellFixtures.eventually { !rig.opened.value.isEmpty })
        #expect(rig.driver.shown == [row.2])
        #expect(rig.opened.value == [URL(string:
            "https://github.com/yuric/leverage/releases/download/v0.1.0-beta.2/Leverage-macOS-arm64.dmg")!])
    }

    @Test func aPromotionStartedAfterTheRecheckCannotChangeTheBuildOpened() async throws {
        let rig = try await AlertRig(update: update, installed: installed)
        rig.holdFetch = true
        rig.driver.choices = [true]
        rig.driver.showUpdaterError(NSError(domain: UpdateFailure.sparkleDomain, code: 2001), acknowledgement: {})
        for await _ in rig.fetching.stream {}
        // The recheck confirms beta.2 (rig.offer); as it returns, a switch to the next build
        // starts: the manifest now marks a pending download and offers nothing.
        rig.release.continuation.finish()
        try #require(await ShellFixtures.eventually { !rig.opened.value.isEmpty })
        rig.offer = .notOffered
        // The address names beta.2's own asset, which a promotion does not move.
        #expect(rig.opened.value == [try #require(AppUpdateInstaller.Target(update)).assetURL])
        #expect(rig.opened.value.first?.path.contains("/v0.1.0-beta.2/") == true)
        #expect(rig.opened.value != [ReleaseGate.downloadURL])
        #expect(rig.driver.shown == [.feedUnreachable])
    }

    @Test func theFeedServersPortIsReadOnlyOnceWritten() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("port")
        // The port file exists before its number is in it.
        try Data().write(to: file)
        // The port is written only after the reader has seen the empty file.
        var emptyLooks = 0
        let port = await FixtureFeed.port(in: folder) {
            emptyLooks += 1
            if emptyLooks == 1 { try? Data("54321".utf8).write(to: file) }
        }
        #expect(emptyLooks == 1)
        #expect(port == 54321)
    }

    @Test func frameworkParsesSignedFeedAndQuitCancelsUnansweredOrSuspendedReadyReply() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = try await FixtureFeed().load(in: folder)
        let offer = ReleaseUpdate(buildID: update.buildID, version: update.version, tag: update.tag,
                                  sequence: 2, sourceRevision: 123)
        let target = try #require(AppUpdateInstaller.Target(offer))
        #expect(item.signingValidationStatus == .succeeded)
        #expect(target.assetURL == item.fileURL?.absoluteURL)
        for quitStage in ["download", "ready", "authorizing", "authorized"] {
            let driver = PromptDriver(hostBundle: .main, delegate: nil)
            var authorizationCount = 0
            var delayed: CheckedContinuation<AppUpdateInstaller.Recheck, Never>?
            driver.configure(target: target) {
                authorizationCount += 1
                if authorizationCount == 2 && quitStage == "authorizing" {
                    return await withCheckedContinuation { delayed = $0 }
                }
                return .confirmed
            }
            #expect(driver.matches(item))
            var replies: [SPUUserUpdateChoice] = []
            driver.offer(item, stage: .notDownloaded, reply: { replies.append($0) }, present: { $0(.install) })
            try #require(await ShellFixtures.eventually { !replies.isEmpty })
            #expect(replies == [.install])
            var quitStarted = false
            var allowedToTerminate = false
            func quit() {
                Task { @MainActor in
                    quitStarted = true
                    await driver.prepareToQuit(sessionInProgress: true)
                    allowedToTerminate = true
                }
            }
            if quitStage == "download" {
                quit()
                try #require(await ShellFixtures.eventually { quitStarted })
            }
            driver.showReady(toInstallAndRelaunch: { replies.append($0) })
            if quitStage == "authorizing" {
                driver.choice?(.install)
                try #require(await ShellFixtures.eventually { delayed != nil })
            } else if quitStage == "authorized" {
                driver.choice?(.install)
                try #require(await ShellFixtures.eventually { replies.count == 2 })
            }
            if !quitStarted { quit() }
            try #require(await ShellFixtures.eventually { quitStarted })
            #expect(allowedToTerminate == (quitStage == "authorized"))
            driver.choice?(.install)
            delayed?.resume(returning: .confirmed)
            await Task.yield()
            #expect(replies == [.install, quitStage == "authorized" ? .install : .skip])
            #expect(driver.authorizedToInstall == (quitStage == "authorized"))
            driver.updateCycleFinished()
            try #require(await ShellFixtures.eventually { allowedToTerminate })
        }
    }

    @Test func updateAppInstallsAndRelaunchesWithoutSparklePrompts() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = try await FixtureFeed().load(in: folder)
        let offer = ReleaseUpdate(buildID: update.buildID, version: update.version, tag: update.tag,
                                  sequence: 2, sourceRevision: 123)
        let target = try #require(AppUpdateInstaller.Target(offer))

        // The release Update App offered: both steps answer Install with no prompt, and the
        // app may relaunch once the ready step is authorized.
        let driver = FreshUpdateDriver(hostBundle: .main, delegate: nil)
        var authorizations = 0
        driver.configure(target: target) { authorizations += 1; return .confirmed }
        var replies: [SPUUserUpdateChoice] = []
        #expect(driver.phase == .feed)
        driver.offer(item, stage: .notDownloaded, reply: { replies.append($0) }, present: driver.presentFound)
        #expect(driver.phase == .download)
        try #require(await ShellFixtures.eventually { replies.count == 1 })
        #expect(!driver.authorizedToInstall)
        driver.showReady(toInstallAndRelaunch: { replies.append($0) })
        try #require(await ShellFixtures.eventually { replies.count == 2 })
        #expect(replies == [.install, .install])
        #expect(authorizations == 2)
        #expect(driver.authorizedToInstall)
    }

    @Test("a recheck that fails before installing skips the update and says why", arguments: [
        (AppUpdateInstaller.Recheck.withdrawn, UpdateFailure.noLongerAvailable),
        (.installationChanged, .bundleChanged), (.couldNotCheck, .offerUnconfirmed),
    ])
    func aFailedRecheckBeforeInstallingIsToldByItsReason(row: (AppUpdateInstaller.Recheck, UpdateFailure)) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = try await FixtureFeed().load(in: folder)
        let offer = ReleaseUpdate(buildID: update.buildID, version: update.version, tag: update.tag,
                                  sequence: 2, sourceRevision: 123)
        let driver = FailureDriver(hostBundle: .main, delegate: nil)
        driver.recordAlerts()
        driver.choices = [true]
        var opened: [URL] = []
        driver.openDownload = { opened.append($0); return true }
        driver.configure(target: try #require(AppUpdateInstaller.Target(offer))) { row.0 }
        var replies: [SPUUserUpdateChoice] = []
        driver.offer(item, stage: .notDownloaded, reply: { replies.append($0) }, present: driver.presentFound)
        try #require(await ShellFixtures.eventually { !driver.shown.isEmpty })
        #expect(replies == [.skip])
        #expect(driver.shown == [row.1])
        #expect(opened.isEmpty)
        #expect(!driver.authorizedToInstall)
    }
}
#endif

#if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
@MainActor
extension AppUpdateInstallerTests {
    @Test("OB-34 the updater's failure alert holds the spotlight only while it shows, including when cancelled",
          arguments: [true, false])
    func failureAlertHoldsTheSpotlight(choosesDownload: Bool) {
        let setup = SetupModel(
            api: FakeOwnerAPI(), store: FakeSetupProgressStore(stored: .skipped), noteRead: { _ in })
        let driver = FailureDriver(hostBundle: .main, delegate: nil)
        driver.setup = { setup }
        var openWhileShown: [Bool] = []
        driver.alertRunner = { _ in
            openWhileShown.append(setup.isSheetOpen)
            return choosesDownload
        }
        var acknowledged = 0
        driver.presentFailure(.downloadNotOpened, acknowledgement: { acknowledged += 1 })
        #expect(openWhileShown == [true])
        #expect(acknowledged == 1)
        #expect(!setup.isSheetOpen, "nothing holds the spotlight once the alert is answered")
    }
}
#endif
