#if LEVERAGE_PUBLIC_RELEASE && os(macOS)
import Foundation
@testable import LeverageAppServices
@testable import LeverageKit

/// The Docker beta's `server/` folder, in the support folder the public app
/// shares with it: its Compose file, its settings and its own release
/// record. The beta's API reads that record and refuses every request,
/// `/v1/health` included, under another build's.
enum BetaServerFolder {
    /// The record the beta app's release check wrote for its own build.
    static let releaseRecord = Data(#"{"build_id":"5e7a1c2d-6b0f-4e3a-9c41-0000000000b8","usable_offline":true,"verified_at":1796000000,"permit_until":1796600000}"#.utf8)

    static func writeReleaseRecord(_ support: URL) throws {
        let folder = support.appendingPathComponent("server/release-status")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try releaseRecord.write(to: folder.appendingPathComponent("status.json"))
    }

    /// Everything under `server/`: each file with its bytes, and each folder.
    static func contents(_ support: URL) throws -> [String: Data] {
        let server = support.appendingPathComponent("server")
        var found = [String: Data]()
        guard let walk = FileManager.default.enumerator(atPath: server.path) else { return found }
        for case let path as String in walk {
            let item = server.appendingPathComponent(path)
            found[path] = InstalledBetaImport.regular(item) ? try Data(contentsOf: item) : Data("folder".utf8)
        }
        return found
    }

    /// This build's release check, as the app runs it before each start of
    /// the workspace and while it runs, against a manifest that allows it.
    @MainActor
    static func checkRelease(_ support: URL, build: String) async -> ReleaseDecision {
        let manifest = #"{"format":1,"revision":1,"minimum_safe_sequence":1,"latest_approved":null,"builds":["#
            + #"{"id":"\#(build)","sequence":1,"version":"0.1.0","status":"candidate"}]}"#
        let gate = ReleaseGate(buildID: build, folder: ManagedGuestServer.releaseRecordFolder(support: support),
                               fetch: { Data(manifest.utf8) })
        return await gate.check(offlineDeadline: { nil })
    }
}
#endif
