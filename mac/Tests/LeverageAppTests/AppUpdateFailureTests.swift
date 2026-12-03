import Foundation
import LeverageKit
import Testing
@testable import LeverageApp

/// How a failed update is told to the owner: the phase that failed, in plain words.
/// The errors below are shaped the way Sparkle 2.9.5 (revision 79bc9e87) builds them; each
/// names its source line, so the table does not just repeat the mapping.
struct AppUpdateFailureTests {
    private static let sparkle = UpdateFailure.sparkleDomain

    private static func error(_ code: Int, domain: String = sparkle, _ info: [String: Any] = [:],
                              under: NSError? = nil) -> NSError {
        var info = info
        if let under { info[NSUnderlyingErrorKey] = under }
        return NSError(domain: domain, code: code, userInfo: info)
    }

    struct Shape: CustomStringConvertible, Sendable {
        let source: String
        let build: @Sendable () -> NSError
        let phase: UpdatePhase
        let expected: UpdateFailure
        var description: String { source }
    }

    private static let shapes: [Shape] = [
        // The feed's signature check fails: parse error 1000 with the verification error below.
        Shape(source: "SUAppcastDriver.m:161", build: { error(1000, under: error(3002)) }, phase: .feed,
              expected: .feedUnreadable),
        Shape(source: "SUAppcastDriver.m:194", build: { error(1000) }, phase: .feed, expected: .feedUnreadable),
        // The feed cannot be downloaded: 2001 over a URL error.
        Shape(source: "SUAppcastDriver.m:293",
              build: { error(2001, under: error(NSURLErrorNotConnectedToInternet, domain: NSURLErrorDomain)) },
              phase: .feed, expected: .feedUnreachable),
        // The update itself cannot be downloaded: the same code 2001, later.
        Shape(source: "SPUDownloadDriver.m:100", build: { error(2001, under: error(-1005, domain: NSURLErrorDomain)) },
              phase: .download, expected: .downloadFailed),
        Shape(source: "SPUDownloader.m:262", build: { error(2000) }, phase: .download, expected: .downloadFailed),
        // A bad archive signature: 4005 over the installer's 4005 over 3002.
        Shape(source: "SPUInstallerDriver.m:109-115 over SUUpdateValidator.m:112",
              build: { error(4005, under: error(4005, under: error(3002))) }, phase: .download,
              expected: .verificationFailed),
        Shape(source: "SPUInstallerDriver.m:109-115 with the validator's error directly below",
              build: { error(4005, under: error(3002)) }, phase: .download, expected: .verificationFailed),
        // Extraction is its own stage, after the archive already passed validation:
        // SPUArchiveExtractionFailed (SPUInstallerDriver.m:320-327) reports SUUnarchivingError.
        Shape(source: "SPUInstallerDriver.m:327", build: { error(3000, under: error(3000)) }, phase: .download,
              expected: .extractionFailed),
        // A validation error anywhere in the chain still wins.
        Shape(source: "SPUInstallerDriver.m:109-115 over an extraction report",
              build: { error(3000, under: error(4005, under: error(3002))) }, phase: .download,
              expected: .verificationFailed),
        // The installer cannot run or fails.
        Shape(source: "SPUInstallerDriver.m:205", build: { error(4005, under: error(4005)) }, phase: .download,
              expected: .installFailed),
        Shape(source: "SPUInstallerDriver.m:432", build: { error(4005) }, phase: .download, expected: .installFailed),
        Shape(source: "SPUInstallerDriver.m:140",
              build: { error(4012, under: error(4005, under: NSError(domain: NSCocoaErrorDomain, code: 513))) },
              phase: .download, expected: .installFailed),
        // The system is too old: no update, with the reason's value 3 under the key's string value.
        Shape(source: "SPUBasicUpdateDriver.m:260 and SUConstants.m:54",
              build: { error(1001, ["SUNoUpdateFoundReason": NSNumber(value: 3)]) }, phase: .feed, expected: .macOSTooOld),
        // Leverage's own refusal of a feed item that is not the approved release (FreshUpdateDriver.invalidRelease).
        Shape(source: "Leverage.AppUpdate code 1",
              build: { error(1, domain: UpdateFailure.leverageDomain) }, phase: .feed, expected: .noLongerAvailable),
    ]

    @Test("each error shaped as Sparkle builds it maps to the phase that failed", arguments: shapes)
    func mapsSparkleShapesToPhases(shape: Shape) {
        #expect(UpdateFailure(error: shape.build(), phase: shape.phase) == shape.expected, "\(shape.source)")
    }

    @Test func extractionHasItsOwnMessageAndDoesNotClaimAFailedVerification() {
        let message = UpdateFailure.extractionFailed.message.lowercased()
        #expect(message.contains("nothing was installed"))
        #expect(!message.contains("verification"))
        let asset = URL(string: "https://github.com/yuric/leverage/releases/download/v0.1.0/Leverage-macOS-arm64.dmg")!
        #expect(UpdateFailure.extractionFailed.recovery(pinnedTo: asset) == .openDownload(asset))
    }

    @Test func theLocationNoticeNamesBothAcceptedPaths() {
        let text = AppUpdateInstaller.BrowserReason.notInApplications.notice.text
        #expect(text.contains("/Applications/Leverage.app"))
        #expect(text.contains("Applications/Leverage.app in your home folder"))
    }

    @Test func aFailedFeedSignatureNeverSaysToCheckTheConnection() {
        let failure = UpdateFailure(error: Self.error(1000, under: Self.error(3002)), phase: .feed)
        #expect(!failure.message.lowercased().contains("connection"))
        #expect(UpdateFailure.feedUnreachable.message.lowercased().contains("connection"))
    }

    @Test func thePhaseTellsAFeedFromADownloadFailure() {
        let download = Self.error(2001)
        #expect(UpdateFailure(error: download, phase: .feed) == .feedUnreachable)
        #expect(UpdateFailure(error: download, phase: .download) == .downloadFailed)
    }

    @Test("the macOS-too-old key is the string Sparkle stores, not its symbol's name")
    func theNoUpdateKeyIsSparkles() {
        // SUConstants.m:54: SPUNoUpdateFoundReasonKey = @"SUNoUpdateFoundReason".
        #expect(UpdateFailure.noUpdateReasonKey == "SUNoUpdateFoundReason")
        let named = Self.error(1001, ["SPUNoUpdateFoundReasonKey": NSNumber(value: 3)])
        #expect(UpdateFailure(error: named, phase: .feed) != .macOSTooOld)
    }

    @Test("codes Sparkle does not surface to the owner, and other reasons, keep the top error's own words", arguments: [
        (UpdateFailure.sparkleDomain, 9999, Optional<Int>.none), (UpdateFailure.sparkleDomain, 5000, nil),
        (UpdateFailure.sparkleDomain, 1001, 1), (UpdateFailure.sparkleDomain, 1001, 5), (UpdateFailure.sparkleDomain, 1001, nil),
        ("Other.Domain", 2001, nil), (UpdateFailure.leverageDomain, 2, nil),
    ])
    func unknownCodesCarryTheTopDescription(row: (String, Int, Int?)) {
        var info: [String: Any] = [NSLocalizedDescriptionKey: "Sparkle said so"]
        info[NSUnderlyingErrorKey] = NSError(domain: NSPOSIXErrorDomain, code: 2, userInfo: [NSLocalizedDescriptionKey: "No such file"])
        if let reason = row.2 { info[UpdateFailure.noUpdateReasonKey] = NSNumber(value: reason) }
        let failure = UpdateFailure(error: NSError(domain: row.0, code: row.1, userInfo: info), phase: .download)
        #expect(failure == .unknown("Sparkle said so"))
        #expect(failure.message.contains("Sparkle said so"))
        #expect(!failure.message.contains("No such file"))
    }

    @Test func verificationSaysNothingWasInstalledAndEachPhaseHasItsOwnWords() {
        #expect(UpdateFailure.verificationFailed.message.lowercased().contains("nothing was installed"))
        #expect(UpdateFailure.noLongerAvailable.message == "This update is no longer available.")
        let phases: [UpdateFailure] = [.feedUnreachable, .feedUnreadable, .downloadFailed, .extractionFailed, .downloadNotOpened, .verificationFailed, .installFailed, .macOSTooOld]
        #expect(Set(phases.map(\.message)).count == phases.count)
    }

    enum Offered: Sendable { case pinnedAsset, channelCopy, nothing }

    /// The recovery each failure offers, row by row: the failed release's pinned disk image,
    /// the channel's copy only after Sparkle rejected that image, or nothing.
    @Test("each failure's recovery", arguments: [
        (UpdateFailure.feedUnreachable, Offered.pinnedAsset), (.feedUnreadable, .pinnedAsset),
        (.downloadFailed, .pinnedAsset), (.extractionFailed, .pinnedAsset), (.installFailed, .pinnedAsset),
        (.unknown("x"), .pinnedAsset), (.verificationFailed, .channelCopy),
        (.macOSTooOld, .nothing), (.noLongerAvailable, .nothing), (.downloadNotOpened, .nothing),
        (.bundleChanged, .nothing), (.offerUnconfirmed, .nothing),
    ])
    func eachFailuresRecovery(row: (UpdateFailure, Offered)) {
        let asset = URL(string: "https://github.com/yuric/leverage/releases/download/v0.1.0/Leverage-macOS-arm64.dmg")!
        let expected: UpdateFailure.Recovery = switch row.1 {
        case .pinnedAsset: .openDownload(asset)
        case .channelCopy: .openDownload(ReleaseGate.downloadURL)
        case .nothing: .acknowledge
        }
        #expect(row.0.recovery(pinnedTo: asset) == expected)
        // With no pinned asset, only the channel's copy is a verified address.
        let unpinned: UpdateFailure.Recovery = row.1 == .nothing ? .acknowledge : .openDownload(ReleaseGate.downloadURL)
        #expect(row.0.recovery(pinnedTo: nil) == unpinned)
    }

    typealias Recheck = AppUpdateInstaller.Recheck

    @Test("what follows Open Download, for each recheck", arguments: [
        (Recheck.confirmed, UpdateFailure.Recovery.Step.open(ReleaseGate.downloadURL)),
        (.withdrawn, .tell(.noLongerAvailable)), (.installationChanged, .tell(.bundleChanged)),
        (.couldNotCheck, .tell(.offerUnconfirmed)), (.stopped, .nothing),
    ])
    func openDownloadFollowsTheRecheck(row: (Recheck, UpdateFailure.Recovery.Step)) {
        #expect(UpdateFailure.Recovery.openDownload(ReleaseGate.downloadURL).step(after: row.0) == row.1)
        // An alert that only acknowledges has no step, whatever the recheck says.
        #expect(UpdateFailure.Recovery.acknowledge.step(after: row.0) == .nothing)
    }

    struct RecheckRow: CustomStringConvertible, Sendable {
        let stopped: Bool, unchanged: Bool, offer: AppUpdateInstaller.OfferStatus, expected: Recheck
        var description: String { "stopped \(stopped), unchanged \(unchanged), \(offer)" }
    }

    private static let offered = ReleaseUpdate(buildID: "e00e0000-0000-4000-8000-000000000002", version: "0.1.0",
                                               tag: "v0.1.0-beta.2", sequence: 2, sourceRevision: 102)
    private static let other = ReleaseUpdate(buildID: "e00e0000-0000-4000-8000-000000000003", version: "0.1.1",
                                             tag: "v0.1.1-beta.1", sequence: 3, sourceRevision: 103)

    @Test("the recheck's reason: quitting, then a replaced app, then the offer", arguments: [
        RecheckRow(stopped: false, unchanged: true, offer: .offered(offered), expected: .confirmed),
        RecheckRow(stopped: false, unchanged: true, offer: .offered(other), expected: .withdrawn),
        RecheckRow(stopped: false, unchanged: true, offer: .notOffered, expected: .withdrawn),
        RecheckRow(stopped: false, unchanged: true, offer: .unknown, expected: .couldNotCheck),
        RecheckRow(stopped: false, unchanged: false, offer: .offered(offered), expected: .installationChanged),
        RecheckRow(stopped: false, unchanged: false, offer: .notOffered, expected: .installationChanged),
        RecheckRow(stopped: false, unchanged: false, offer: .unknown, expected: .installationChanged),
        RecheckRow(stopped: true, unchanged: false, offer: .unknown, expected: .stopped),
        RecheckRow(stopped: true, unchanged: true, offer: .offered(offered), expected: .stopped),
    ])
    func theRecheckNamesItsReason(row: RecheckRow) {
        #expect(Recheck(stopped: row.stopped, installationUnchanged: row.unchanged, offer: row.offer,
                        expected: Self.offered) == row.expected)
    }

    @Test func eachRecheckReasonHasItsOwnExistingSentence() {
        #expect(Recheck.confirmed.failure == nil)
        #expect(Recheck.stopped.failure == nil)
        #expect(Recheck.withdrawn.failure?.message == ShellCopy.updateNoLongerAvailable.text)
        #expect(Recheck.installationChanged.failure?.message == ShellCopy.updateBundleChanged.text)
        #expect(Recheck.couldNotCheck.failure?.message == ShellCopy.updateFeedUnreachable.text)
    }
}
