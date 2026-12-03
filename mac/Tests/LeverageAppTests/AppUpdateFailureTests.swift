import Foundation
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
        #expect(UpdateFailure.extractionFailed.offersDownload)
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

    @Test func verificationSaysNothingWasInstalledAndOnlyHelpfulCasesOfferTheDownload() {
        #expect(UpdateFailure.verificationFailed.message.lowercased().contains("nothing was installed"))
        #expect(UpdateFailure.noLongerAvailable.message == "This update is no longer available.")
        let offers = [UpdateFailure.feedUnreachable, .feedUnreadable, .downloadFailed, .extractionFailed, .verificationFailed, .installFailed, .unknown("x")]
        for failure in offers { #expect(failure.offersDownload, "\(failure)") }
        for failure in [UpdateFailure.macOSTooOld, .noLongerAvailable, .downloadNotOpened, .bundleChanged] { #expect(!failure.offersDownload, "\(failure)") }
        let phases: [UpdateFailure] = [.feedUnreachable, .feedUnreadable, .downloadFailed, .extractionFailed, .downloadNotOpened, .verificationFailed, .installFailed, .macOSTooOld]
        #expect(Set(phases.map(\.message)).count == phases.count)
    }
}
