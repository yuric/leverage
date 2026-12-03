import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The stand-ins' copy (`StandIns.copy(into:)`), which every test that runs
/// a stand-in tool makes while other tests start programs at the same time.
@Suite("Stand-in copies", .timeLimit(.minutes(Patience.minutes(1))))
struct StandInsCopyTests {
    /// On Linux a program started while a file is open for writing keeps
    /// that descriptor unless it is closed on exec, and the kernel refuses
    /// to run a file anyone holds open for writing (ETXTBSY): a stand-in
    /// tool another test's program held open exited with 126.
    @Test("a file the copy writes is closed in a program started while it is open, so it runs at once")
    func writtenFileIsClosedOnExec() async throws {
        let folder = try TemporaryFolder(prefix: "standins-copy")
        let program = folder.path("program")
        let handle = try StandIns.createFile(at: program, permissions: 0o755)
        let flags = fcntl(handle.fileDescriptor, F_GETFD)
        #expect(flags >= 0 && flags & FD_CLOEXEC != 0, "the descriptor is closed on exec")
        try handle.write(contentsOf: Data("#!/bin/sh\nexit 0\n".utf8))

        // Another test starts a program while this file is still open.
        let other = try Subprocess.start(SubprocessRequest(
            executable: "/bin/sleep", arguments: ["30"], environment: [:]))
        defer { other.stop() }
        try handle.close()

        let result = try await Subprocess.run(SubprocessRequest(
            executable: program.path, arguments: [], environment: [:],
            timeLimit: Patience.scaled(.seconds(10))))
        #expect(result.succeeded, "the copied program runs while the other program still runs")
    }

    @Test("the copy holds every file of the stand-ins with the same bytes, and runnable programs")
    func copyIsFaithful() throws {
        let folder = try TemporaryFolder(prefix: "standins-copy")
        let tools = try StandIns.copy(into: folder.url)
        let source = Self.files(under: StandIns.sourceFolder)
        let copied = Self.files(under: tools.root)
        #expect(!source.isEmpty)
        #expect(copied.keys.sorted() == source.keys.sorted())
        for (path, bytes) in source {
            #expect(copied[path] == bytes, "\(path) differs")
        }
        for program in StandIns.toolNames.map(tools.tool) + [tools.docker, tools.runner, tools.installer] {
            let mode = try FileManager.default.attributesOfItem(atPath: program.path)[.posixPermissions] as? Int
            #expect(mode == 0o755, "\(program.lastPathComponent)")
        }
    }

    /// Every regular file under `root` by its path relative to `root`,
    /// leaving out what the copy leaves out (`state`, `__pycache__`).
    private static func files(under root: URL) -> [String: Data] {
        var found: [String: Data] = [:]
        let prefix = root.resolvingSymlinksInPath().path + "/"
        guard let walk = FileManager.default.enumerator(
            at: root.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isRegularFileKey])
        else { return found }
        for case let url as URL in walk {
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(prefix) else { continue }
            let relative = String(path.dropFirst(prefix.count))
            if ["state", "__pycache__"].contains(relative.split(separator: "/").first.map(String.init)) {
                continue
            }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            found[relative] = try? Data(contentsOf: url)
        }
        return found
    }
}
