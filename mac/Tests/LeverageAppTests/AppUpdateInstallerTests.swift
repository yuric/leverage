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
        #expect(await driver.activate(update, currentOffer: { nil }) == .unavailable)
        #expect(opened.isEmpty)
        // FR-001: the verified download opens at once, and the outcome carries the reason.
        #expect(await driver.activate(update, currentOffer: { update }) == .openedInBrowser(.sourceBuild))
        #expect(opened == [ReleaseGate.downloadURL])
    }

    @Test func eachIneligibleInstallationOpensTheDownloadWithItsOwnReason() async {
        for reason in [AppUpdateInstaller.BrowserReason.sourceBuild, .notInApplications, .changedSinceLaunch] {
            var opened: [URL] = []
            let driver = AppUpdateInstaller(installation: { .failure(reason) }, openDownload: { opened.append($0); return true })
            #expect(await driver.activate(update, currentOffer: { update }) == .openedInBrowser(reason))
            #expect(opened == [ReleaseGate.downloadURL])
        }
    }

    @Test func sourceBuildReportsAnUnopenedDownload() async {
        let driver = AppUpdateInstaller(installation: { .failure(.sourceBuild) }, openDownload: { _ in false })
        #expect(await driver.activate(update, currentOffer: { update }) == .failed)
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
        #expect(await driver.activate(update, currentOffer: { update }) == .started)
        #expect(await authorize?() == true)
        onDisk = AppUpdateInstaller.Installation(bundleURL: installed.bundleURL,
            buildID: installed.buildID, sourceRevision: installed.sourceRevision, codeHash: Data([2]))
        #expect(await authorize?() == false)
        #expect(await driver.activate(update, currentOffer: { update }) == .bundleChangedOnDisk)
    }

    @Test func inPlaceInstallUsesExactSignedReleaseURLsAndVersion() async throws {
        var target: AppUpdateInstaller.Target?
        var authorize: AppUpdateInstaller.Authorization?
        let offered = Locked<ReleaseUpdate?>(update)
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
        #expect(await authorize?() == true)
        offered.value = nil
        #expect(await authorize?() == false)
    }

    @Test func publicBuildOffersDownloadForLegacyReleaseWithoutSourceRevision() async {
        let legacy = ReleaseUpdate(
            buildID: update.buildID, version: update.version, tag: update.tag, sequence: update.sequence
        )
        let driver = AppUpdateInstaller(installation: { .success(installed) }, openDownload: { $0 == ReleaseGate.downloadURL },
            startInPlace: { _, _ in .failed })
        #expect(await driver.activate(legacy, currentOffer: { legacy }) == .openedInBrowser(.releaseNeedsDownload))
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
        from http.server import SimpleHTTPRequestHandler, HTTPServer
        from pathlib import Path
        with HTTPServer(('127.0.0.1', 0), SimpleHTTPRequestHandler) as server:
            Path('port').write_text(str(server.server_port))
            server.serve_forever()
        """]
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }
        let portFile = folder.appendingPathComponent("port")
        try #require(await ShellFixtures.eventually { FileManager.default.fileExists(atPath: portFile.path) })
        let port = try #require(Int(String(contentsOf: portFile, encoding: .utf8)))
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

    private func openDownloadDriver(authorized: @escaping () -> Bool, opens: Bool, opened: Locked<[URL]>,
                                    installationUnchanged: @escaping () -> Bool = { true })
        async throws -> FailureDriver {
        let driver = FailureDriver(hostBundle: .main, delegate: nil)
        driver.recordAlerts()
        driver.choices = [true]
        driver.openDownload = { opened.value.append($0); return opens }
        driver.configure(target: try #require(AppUpdateInstaller.Target(update)), authorize: { authorized() },
                         installationUnchanged: { installationUnchanged() })
        return driver
    }

    @Test func openDownloadFromAFailureAlertRechecksTheOfferFirst() async throws {
        let offered = Locked<Bool>(true)
        let opened = Locked<[URL]>([])
        let driver = try await openDownloadDriver(authorized: { offered.value }, opens: true, opened: opened)
        var acknowledged = false
        // The offer changes while the alert is open.
        driver.alertRunner = { [unowned driver] failure in
            driver.shown.append(failure)
            offered.value = false
            return driver.shown.count == 1
        }
        driver.showUpdaterError(NSError(domain: UpdateFailure.sparkleDomain, code: 2001), acknowledgement: { acknowledged = true })
        try #require(await ShellFixtures.eventually { driver.shown.count == 2 })
        #expect(driver.shown == [.feedUnreachable, .noLongerAvailable])
        #expect(opened.value.isEmpty)
        #expect(acknowledged)
    }

    @Test func openDownloadFromAFailureAlertOpensTheDownloadWhileTheOfferStands() async throws {
        let opened = Locked<[URL]>([])
        let driver = try await openDownloadDriver(authorized: { true }, opens: true, opened: opened)
        driver.showUpdaterError(NSError(domain: UpdateFailure.sparkleDomain, code: 2001), acknowledgement: {})
        try #require(await ShellFixtures.eventually { !opened.value.isEmpty })
        // The address pinned to the offered release, not the moving /download/mac.
        #expect(opened.value == [try #require(AppUpdateInstaller.Target(update)).assetURL])
        #expect(driver.shown == [.feedUnreachable])
    }

    @Test func aReplacedAppIsToldToReopenNotThatTheUpdateIsGone() async throws {
        let opened = Locked<[URL]>([])
        let driver = try await openDownloadDriver(authorized: { false }, opens: true, opened: opened,
                                                  installationUnchanged: { false })
        driver.showUpdaterError(NSError(domain: UpdateFailure.sparkleDomain, code: 2001), acknowledgement: {})
        try #require(await ShellFixtures.eventually { driver.shown.count == 2 })
        #expect(driver.shown == [.feedUnreachable, .bundleChanged])
        #expect(UpdateFailure.bundleChanged.message == ShellCopy.updateBundleChanged.text)
        #expect(opened.value.isEmpty)
    }

    @Test func aBrowserThatWillNotOpenIsToldInsteadOfSwallowed() async throws {
        let opened = Locked<[URL]>([])
        let driver = try await openDownloadDriver(authorized: { true }, opens: false, opened: opened)
        driver.showUpdaterError(NSError(domain: UpdateFailure.sparkleDomain, code: 2001), acknowledgement: {})
        try #require(await ShellFixtures.eventually { driver.shown.count == 2 })
        #expect(driver.shown == [.feedUnreachable, .downloadNotOpened])
        #expect(UpdateFailure.downloadNotOpened.message == ShellCopy.updateOpenFailed.text)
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
            var delayed: CheckedContinuation<Bool, Never>?
            driver.configure(target: target) {
                authorizationCount += 1
                if authorizationCount == 2 && quitStage == "authorizing" {
                    return await withCheckedContinuation { delayed = $0 }
                }
                return true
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
            delayed?.resume(returning: true)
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
        driver.configure(target: target) { authorizations += 1; return true }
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
}
#endif
