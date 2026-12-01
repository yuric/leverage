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
        let driver = AppUpdateInstaller(installation: { nil }, openDownload: { opened.append($0); return true })
        #expect(await driver.activate(update, currentOffer: { nil }) == .unavailable)
        #expect(opened.isEmpty)
        #expect(await driver.activate(update, currentOffer: { update }) == .downloadedInBrowser)
        #expect(opened == [ReleaseGate.downloadURL])
    }

    @Test func sourceBuildReportsAnUnopenedDownload() async {
        let driver = AppUpdateInstaller(installation: { nil }, openDownload: { _ in false })
        #expect(await driver.activate(update, currentOffer: { update }) == .failed)
    }

    @Test func staleSignedBundleCannotStartOrContinueAnInstall() async {
        var onDisk = installed
        var authorize: AppUpdateInstaller.Authorization?
        let driver = AppUpdateInstaller(
            installation: { onDisk }, openDownload: { _ in false },
            startInPlace: { _, authorization in authorize = authorization; return .started }
        )
        #expect(await driver.activate(update, currentOffer: { update }) == .started)
        #expect(await authorize?() == true)
        onDisk = AppUpdateInstaller.Installation(bundleURL: installed.bundleURL,
            buildID: installed.buildID, sourceRevision: installed.sourceRevision, codeHash: Data([2]))
        #expect(await authorize?() == false)
        #expect(await driver.activate(update, currentOffer: { update }) == .failed)
    }

    @Test func inPlaceInstallUsesExactSignedReleaseURLsAndVersion() async throws {
        var target: AppUpdateInstaller.Target?
        var authorize: AppUpdateInstaller.Authorization?
        let offered = Locked<ReleaseUpdate?>(update)
        let driver = AppUpdateInstaller(
            installation: { installed }, openDownload: { _ in false },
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

    @Test func publicBuildUsesDownloadForLegacyReleaseWithoutSourceRevision() async {
        let legacy = ReleaseUpdate(
            buildID: update.buildID, version: update.version, tag: update.tag, sequence: update.sequence
        )
        let driver = AppUpdateInstaller(installation: { installed }, openDownload: { $0 == ReleaseGate.downloadURL },
            startInPlace: { _, _ in .failed })
        #expect(await driver.activate(legacy, currentOffer: { legacy }) == .downloadedInBrowser)
    }
}
