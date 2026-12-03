import Foundation
import LeverageKit

/// Where in the update the failure happened, as far as the driver has seen:
/// looking for the update in the release feed, or downloading it.
enum UpdatePhase: Equatable {
    case feed, download
}

/// The phase in which an update failed, read from the error Sparkle reports.
/// Which codes reach the owner, and in what shape, comes from Sparkle 2.9.5
/// (revision 79bc9e87); each mapping names its source line. Sparkle shows an
/// error only through `showUpdaterError` and `showUpdateNotFoundWithError`
/// (SPUUIBasedUpdateDriver.m, `_abortUpdateWithError`), and not for
/// SUInstallationCanceledError (4007) or SUInstallationAuthorizeLaterError
/// (4008), which are dismissed silently.
enum UpdateFailure: Equatable {
    case feedUnreachable, feedUnreadable, downloadFailed, extractionFailed, verificationFailed, installFailed, macOSTooOld
    case noLongerAvailable
    /// Not a Sparkle error: the browser would not open the verified download.
    case downloadNotOpened
    /// Not a Sparkle error: the app on disk was replaced while the alert was open.
    case bundleChanged
    /// Not a Sparkle error: the release record could not be read to check the offer again,
    /// for example a timeout. It says nothing about whether the update is still offered.
    case offerUnconfirmed
    case unknown(String)

    static let sparkleDomain = "SUSparkleErrorDomain"
    static let leverageDomain = "Leverage.AppUpdate"
    /// The value of Sparkle's `SPUNoUpdateFoundReasonKey` (SUConstants.m:54), which is not
    /// its symbol's name.
    static let noUpdateReasonKey = "SUNoUpdateFoundReason"

    private static let noUpdate = 1001
    private static let systemIsTooOld = 3

    /// The one place that turns an error's domain and code into a phase.
    /// `underlying` holds the codes of the Sparkle errors nested below the top one,
    /// outermost first.
    static func classify(domain: String, code: Int, underlying: [Int] = [], phase: UpdatePhase,
                         noUpdateReason: Int?, description: String) -> UpdateFailure {
        if domain == leverageDomain, code == 1 { return .noLongerAvailable }
        guard domain == sparkleDomain else { return .unknown(description) }
        // SUAppcastDriver.m:161 (the feed's own signature failed, with 3002 below it) and :194
        // (the feed did not parse). It is the feed that failed, not an archive.
        if code == 1000 { return .feedUnreadable }
        // A bad archive signature is SUInstallationError (4005) with SUValidationError
        // (3002) below it: SUUpdateValidator.m:112 under SPUInstallerDriver.m:109-115.
        if code == 3002 || underlying.contains(3002) { return .verificationFailed }
        switch code {
        // The feed's download failed (SUAppcastDriver.m:293) or the update's did
        // (SPUDownloadDriver.m:100 and :264); only the phase tells them apart.
        case 2001: return phase == .feed ? .feedUnreachable : .downloadFailed
        // The download's temporary folder (SPUDownloader.m:262 and :271).
        case 2000: return .downloadFailed
        // The archive had passed validation and would not unarchive: its own stage,
        // SPUArchiveExtractionFailed (SPUInstallerDriver.m:320-327). A validation error in
        // the chain was matched above.
        case 3000: return .extractionFailed
        // The installer failed (SPUInstallerDriver.m:205, :268, :286, :432, :478) or could
        // not write to the app (SPUInstallerDriver.m:140).
        case 4005, 4012: return .installFailed
        // SPUBasicUpdateDriver.m:260 with the reason SPUNoUpdateFoundReasonSystemIsTooOld.
        case noUpdate where noUpdateReason == systemIsTooOld: return .macOSTooOld
        default: return .unknown(description)
        }
    }

    init(error: Error, phase: UpdatePhase) {
        let ns = error as NSError
        var codes: [Int] = []
        var next = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        while let inner = next, codes.count < 8, inner.domain == Self.sparkleDomain {
            codes.append(inner.code)
            next = inner.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        let reason = (ns.userInfo[Self.noUpdateReasonKey] as? NSNumber)?.intValue
        // An unknown error keeps the words of the error Sparkle reports, not the innermost ones.
        self = Self.classify(domain: ns.domain, code: ns.code, underlying: codes, phase: phase,
                             noUpdateReason: reason, description: ns.localizedDescription)
    }

    var copy: ShellCopy {
        switch self {
        case .feedUnreachable: .updateFeedUnreachable
        case .feedUnreadable: .updateFeedUnreadable
        case .downloadFailed: .updateDownloadFailed
        case .extractionFailed: .updateExtractionFailed
        case .downloadNotOpened: .updateOpenFailed
        case .bundleChanged: .updateBundleChanged
        case .offerUnconfirmed: .updateFeedUnreachable
        case .verificationFailed: .updateVerificationFailed
        case .installFailed: .updateInstallFailed
        case .macOSTooOld: .updateMacOSTooOld
        case .noLongerAvailable: .updateNoLongerAvailable
        case .unknown: .updateFailedUnknown
        }
    }

    var message: String {
        if case .unknown(let detail) = self { return copy.filled(["detail": detail]) }
        return copy.text
    }

    /// What the alert offers after a failure.
    enum Recovery: Equatable {
        /// Only acknowledging: the download would not help, or the alert follows a recheck.
        case acknowledge
        /// Open Download, which opens this address once the offer is confirmed again.
        case openDownload(URL)

        /// What follows the owner's choice of Open Download, once the offer that started the
        /// update was checked again: the download, or the reason it cannot open.
        func step(after recheck: AppUpdateInstaller.Recheck) -> Step {
            guard case .openDownload(let url) = self else { return .nothing }
            if recheck == .confirmed { return .open(url) }
            return recheck.failure.map(Step.tell) ?? .nothing
        }

        enum Step: Equatable {
            case open(URL), tell(UpdateFailure), nothing
        }
    }

    /// The recovery each failure offers. The download is always the Mac download the release
    /// channel owns, `ReleaseGate.downloadURL`, whose bytes the channel checks against the
    /// approved release's checksum, and which serves the offered release while the manifest
    /// offers it. It is never the tagged release asset Sparkle fetched: after that asset
    /// failed verification or could not be unpacked, its address would offer the same bytes
    /// with no check at all.
    var recovery: Recovery {
        switch self {
        case .feedUnreachable, .feedUnreadable, .downloadFailed, .extractionFailed, .verificationFailed,
             .installFailed, .unknown:
            .openDownload(ReleaseGate.downloadURL)
        // The download needs the same macOS; the others follow a recheck or a refused browser.
        case .macOSTooOld, .noLongerAvailable, .downloadNotOpened, .bundleChanged, .offerUnconfirmed:
            .acknowledge
        }
    }
}
