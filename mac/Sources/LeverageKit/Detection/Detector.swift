import Foundation

/// How a reply file a detector rule follows was obtained (plan HD-8). The
/// reply files' `meta.basis` spells it the same way.
public enum ReplyBasis: String, CaseIterable, Sendable {
    /// Recorded on this Mac from a tool with no login (a folder that never
    /// held one, or this Mac as it is for Grok).
    case recordedNoLogin = "recorded_no_login"
    /// Made up: no reply of this kind has been seen.
    case invented
    /// Made to follow observed text, which the file names.
    case madeFromObserved = "made_from_observed"
}

/// One fixed rule of a detector, and the reply file that drives it.
public struct DetectorRule: Equatable, Sendable {
    /// What the rule recognises, in a few words.
    public let name: String
    /// The reply file under `mac/Tests/StandIns/replies/<provider>/`.
    public let replyFile: String
    public let basis: ReplyBasis

    public init(name: String, replyFile: String, basis: ReplyBasis) {
        self.name = name
        self.replyFile = replyFile
        self.basis = basis
    }
}

/// A harness's detector (plan HD-5, HD-7): fixed rules in code that turn the
/// evidence of one failed run into an outcome. It reads the evidence and
/// gives back none of its text. Each command-line harness's translation in
/// the runner (`Harnesses/<Harness>/<Harness>Translation.swift`, ADR 0022)
/// is one, reads a tool run's record, and its rules follow the reply files
/// of every login it accepts. A failed provider request's
/// `HTTPReplyRecord` is judged by `HTTPOutcomes` from the provider's rules.
public protocol Detector: Sendable {
    /// The tool versions its rules were tested against.
    var testedToolVersions: [String] { get }
    var rules: [DetectorRule] { get }
    /// The outcome of `evidence`, a failed run's. `now` is when the run
    /// ended, for a reply that states its reset time relative to it.
    func outcome(of evidence: RunEvidence, at now: Date) -> RunOutcome
}
