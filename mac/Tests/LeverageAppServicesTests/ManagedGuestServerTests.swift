#if (LEVERAGE_MANAGED_CANDIDATE || LEVERAGE_PUBLIC_RELEASE) && os(macOS)
import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageAppServices

/// The candidate's workspace process, played by a script that records its
/// disk and mode and then fails, so that no workspace starts.
@Suite("Managed guest server")
struct ManagedGuestServerTests {
    private static let releaseID = "f53ee094-b71d-4216-9dd8-d365d1dc83e5"

    @Test("a managed workspace belongs to its first build; the native runtime keeps its own build record")
    func workspaceBuildRecord() async throws {
        let folder = try TemporaryFolder(prefix: "managed build record")
        defer { folder.remove() }
        let calls = folder.path("calls")
        let program = folder.path("workspace")
        // The stand-in workspace records its disk and mode, then fails.
        try "#!/bin/sh\necho \"$1 $6\" >> \"$(dirname \"$0\")/calls\"\nexit 1\n"
            .write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        let other = UUID().uuidString.lowercased()
        func start(_ support: URL, _ name: String = "guest", binds: Bool = true, build: String) async throws -> ServerState {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            return await ManagedGuestServer(support: support, executable: program, buildID: build,
                log: Log(component: "test", write: { _ in }), workspaceDirectoryName: name, bindsWorkspaceToBuild: binds).start()
        }
        func recorded() -> [String] {
            ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        let failed = ServerState.failed(reason: "The workspace could not start.")

        let managed = folder.path("managed")
        #expect(try await start(managed, build: Self.releaseID) == failed)
        #expect(try String(contentsOf: managed.appendingPathComponent("guest-build"), encoding: .utf8) == Self.releaseID)
        #expect(recorded() == [managed.appendingPathComponent("guest").path + " seed"])
        try FileManager.default.createDirectory(at: managed.appendingPathComponent("guest"), withIntermediateDirectories: true)
        #expect(try await start(managed, build: other) == failed)
        let unrecorded = folder.path("unrecorded")
        try FileManager.default.createDirectory(at: unrecorded.appendingPathComponent("guest"), withIntermediateDirectories: true)
        #expect(try await start(unrecorded, build: Self.releaseID) == failed)
        #expect(recorded().count == 1)

        let native = folder.path("native")
        try FileManager.default.createDirectory(at: native.appendingPathComponent("native"), withIntermediateDirectories: true)
        #expect(try await start(native, "native", binds: false, build: other) == failed)
        #expect(recorded().last == native.appendingPathComponent("native").path + " reopen")
        #expect(!FileManager.default.fileExists(atPath: native.appendingPathComponent("native-build").path))
    }
}
#endif
