import Foundation
import Testing
@testable import LeverageApp

/// How a failed update is told to the owner: the phase that failed, in plain words.
struct AppUpdateFailureTests {
    private static let sparkle = UpdateFailure.sparkleDomain

    private static let table: [(String, Int, UpdateFailure)] = [
        (sparkle, 1000, .feedUnreachable), (sparkle, 1002, .feedUnreachable), (sparkle, 1004, .feedUnreachable),
        (NSURLErrorDomain, NSURLErrorNotConnectedToInternet, .feedUnreachable),
        (sparkle, 2000, .downloadFailed), (sparkle, 2001, .downloadFailed),
        (sparkle, 3000, .verificationFailed), (sparkle, 3001, .verificationFailed),
        (sparkle, 3002, .verificationFailed), (sparkle, 4009, .verificationFailed),
        (sparkle, 4000, .installFailed), (sparkle, 4001, .installFailed), (sparkle, 4002, .installFailed),
        (sparkle, 4003, .installFailed), (sparkle, 4004, .installFailed), (sparkle, 4005, .installFailed),
        (sparkle, 4006, .installFailed), (sparkle, 4007, .installFailed), (sparkle, 4008, .installFailed),
        (sparkle, 4010, .installFailed), (sparkle, 4012, .installFailed),
        (UpdateFailure.leverageDomain, 1, .noLongerAvailable),
    ]

    @Test("each Sparkle code and Leverage's own error maps to the phase that failed", arguments: table)
    func mapsCodesToPhases(row: (String, Int, UpdateFailure)) {
        #expect(UpdateFailure.classify(domain: row.0, code: row.1, noUpdateReason: nil, description: "x") == row.2)
    }

    @Test func aTooOldSystemIsTold() {
        #expect(UpdateFailure.classify(domain: Self.sparkle, code: 1001, noUpdateReason: 3, description: "x") == .macOSTooOld)
    }

    @Test("unknown codes and other no-update reasons keep Sparkle's own words", arguments: [
        (UpdateFailure.sparkleDomain, 9999, Optional<Int>.none), (UpdateFailure.sparkleDomain, 5000, nil),
        (UpdateFailure.sparkleDomain, 1001, 1), (UpdateFailure.sparkleDomain, 1001, 5), (UpdateFailure.sparkleDomain, 1001, nil),
        ("Other.Domain", 2001, nil), (UpdateFailure.leverageDomain, 2, nil),
    ])
    func unknownCodesCarryTheDescription(row: (String, Int, Int?)) {
        let failure = UpdateFailure.classify(domain: row.0, code: row.1, noUpdateReason: row.2, description: "Sparkle said so")
        #expect(failure == .unknown("Sparkle said so"))
        #expect(failure.message.contains("Sparkle said so"))
    }

    @Test func verificationSaysNothingWasInstalledAndOnlyHelpfulCasesOfferTheDownload() {
        #expect(UpdateFailure.verificationFailed.message.lowercased().contains("nothing was installed"))
        #expect(UpdateFailure.noLongerAvailable.message == "This update is no longer available.")
        let offers = [UpdateFailure.feedUnreachable, .downloadFailed, .verificationFailed, .installFailed, .unknown("x")]
        for failure in offers { #expect(failure.offersDownload, "\(failure)") }
        for failure in [UpdateFailure.macOSTooOld, .noLongerAvailable] { #expect(!failure.offersDownload, "\(failure)") }
        let phases: [UpdateFailure] = [.feedUnreachable, .downloadFailed, .verificationFailed, .installFailed, .macOSTooOld]
        #expect(Set(phases.map(\.message)).count == phases.count)
    }

    @Test func theErrorOverloadReadsDomainCodeReasonAndDescription() {
        let tooOld = NSError(domain: Self.sparkle, code: 1001, userInfo: [
            NSLocalizedDescriptionKey: "d", UpdateFailure.noUpdateReasonKey: NSNumber(value: 3)])
        #expect(UpdateFailure(error: tooOld) == .macOSTooOld)
        let download = NSError(domain: Self.sparkle, code: 2001, userInfo: nil)
        #expect(UpdateFailure(error: download) == .downloadFailed)
        let wrapped = NSError(domain: "Other", code: 7, userInfo: [NSUnderlyingErrorKey: download])
        #expect(UpdateFailure(error: wrapped) == .downloadFailed)
    }

    @Test func ineligibleInstallationsNameTheirReason() {
        let reasons: [AppUpdateInstaller.BrowserReason] = [.sourceBuild, .notInApplications, .changedSinceLaunch, .releaseNeedsDownload]
        #expect(Set(reasons.map(\.notice.text)).count == reasons.count)
        #expect(AppUpdateInstaller.BrowserReason.sourceBuild.notice.text.lowercased().contains("source build"))
        #expect(AppUpdateInstaller.BrowserReason.notInApplications.notice.text.contains("Applications"))
    }
}
