import Foundation
import LeverageKit

/// Checks a downloaded program's code signature without running it: the
/// signature must be valid under `codesign --strict`, chain to Apple's
/// Developer ID, name the vendor's team, and Apple must have notarized it.
/// Anything else, including a Mac without `codesign`, is a refusal.
enum CodeSignature {
    static let codesign = "/usr/bin/codesign"

    /// The designated requirement the program must satisfy.
    static func requirement(team: String) -> String {
        "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and notarized"
    }

    static func arguments(program: URL, team: String) -> [String] {
        [
            "--verify", "--strict", "--all-architectures", "--check-notarization",
            "-R=\(requirement(team: team))", program.path,
        ]
    }

    static func verify(_ program: URL, team: String) async -> Bool {
        guard team.wholeMatch(of: /[A-Z0-9]{10}/) != nil,
              FileManager.default.isExecutableFile(atPath: codesign) else { return false }
        let request = SubprocessRequest(
            executable: codesign, arguments: arguments(program: program, team: team),
            environment: ["PATH": "/usr/bin:/bin"], timeLimit: .seconds(120), maximumOutputBytes: 1 << 16)
        guard let result = try? await Subprocess.run(request) else { return false }
        return result.succeeded
    }
}
