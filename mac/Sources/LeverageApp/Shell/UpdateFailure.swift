import Foundation

/// The phase in which an update failed, read from the error Sparkle reports.
/// The codes are those of Sparkle 2.9.5's `SUErrors.h`; anything not listed
/// there keeps Sparkle's own description.
enum UpdateFailure: Equatable {
    case feedUnreachable, downloadFailed, verificationFailed, installFailed, macOSTooOld, noLongerAvailable
    case unknown(String)

    static let sparkleDomain = "SUSparkleErrorDomain"
    static let leverageDomain = "Leverage.AppUpdate"
    /// Sparkle's `SPUNoUpdateFoundReasonKey`.
    static let noUpdateReasonKey = "SPUNoUpdateFoundReasonKey"
    private static let systemIsTooOld = 3

    /// The one place that turns an error's domain and code into a phase.
    static func classify(domain: String, code: Int, noUpdateReason: Int?, description: String) -> UpdateFailure {
        switch domain {
        case leverageDomain:
            return code == 1 ? .noLongerAvailable : .unknown(description)
        case NSURLErrorDomain:
            return .feedUnreachable
        case sparkleDomain:
            switch code {
            case 1000, 1002, 1004: return .feedUnreachable
            case 2000, 2001: return .downloadFailed
            case 3000...3002, 4009: return .verificationFailed
            case 4000...4008, 4010, 4012: return .installFailed
            case 1001 where noUpdateReason == systemIsTooOld: return .macOSTooOld
            default: return .unknown(description)
            }
        default:
            return .unknown(description)
        }
    }

    init(error: Error) {
        let ns = error as NSError
        let reason = (ns.userInfo[Self.noUpdateReasonKey] as? NSNumber)?.intValue
        let direct = Self.classify(domain: ns.domain, code: ns.code, noUpdateReason: reason, description: ns.localizedDescription)
        // A wrapper from outside Sparkle may carry Sparkle's error underneath.
        if case .unknown = direct, let inner = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            self = Self(error: inner)
        } else {
            self = direct
        }
    }

    var copy: ShellCopy {
        switch self {
        case .feedUnreachable: .updateFeedUnreachable
        case .downloadFailed: .updateDownloadFailed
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

    /// Whether opening the verified download in the browser is a way forward.
    var offersDownload: Bool {
        switch self {
        case .macOSTooOld, .noLongerAvailable: false
        default: true
        }
    }
}
