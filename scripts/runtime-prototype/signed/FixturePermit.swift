import Foundation
@testable import LeverageKit

// This test-only writer is built separately from the signed diagnostic app.
// It exercises ReleaseGate with a local manifest for exactly one synthetic
// build. Neither a release identifier nor an external manifest is an input.
@main
struct FixturePermit {
    @MainActor static func main() async throws {
        guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileReadInvalidFileName) }
        let buildID = "32ee0f02-9f12-444d-be47-c70e380ff052"
        let manifest = Data("""
            {"format":1,"revision":1,"minimum_safe_sequence":1,"latest_approved":null,
             "builds":[{"id":"\(buildID)","version":"runtime-probe","sequence":1,"status":"candidate"}]}
            """.utf8)
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let gate = ReleaseGate(buildID: buildID, folder: folder, fetch: { manifest })
        guard await gate.check(offlineDeadline: { nil }) == .allowed else { throw CocoaError(.fileReadCorruptFile) }
    }
}
