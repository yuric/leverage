import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A child inherits only its standard input, output and error: no other
/// descriptor the parent holds open, even one opened without close-on-exec
/// (a log file, a socket, the pipe carrying another child's token).
@Suite("Subprocess descriptors")
struct SubprocessDescriptorTests {
    /// Prints `open N` for each argument N that is an open descriptor of
    /// the shell itself (`/dev/fd` is the calling process's table on macOS
    /// and Linux), `missing` when 0, 1 or 2 is not open, then copies its
    /// standard input to its output.
    private static let probe = """
        for fd in 0 1 2; do [ -e /dev/fd/$fd ] || echo missing; done
        for fd in "$@"; do [ -e /dev/fd/$fd ] && echo "open $fd"; done
        cat
        """

    private func request(_ descriptors: [Int32], folder: String? = nil) -> SubprocessRequest {
        .init(executable: "/bin/sh", arguments: ["-c", Self.probe, "sh"] + descriptors.map { "\($0)" },
              environment: ["PATH": "/usr/bin:/bin"], workingDirectory: folder,
              timeLimit: Patience.scaled(.seconds(30)))
    }

    @Test("a descriptor opened without close-on-exec does not reach a child that runs", arguments: [false, true])
    func runInheritsNothing(inFolder: Bool) async throws {
        let leaked = try Leaked()
        defer { leaked.release() }
        let folder = try TemporaryFolder(prefix: "subprocess-fd")
        defer { folder.remove() }

        let result = try await Subprocess.run(request(leaked.descriptors, folder: inFolder ? folder.url.path : nil))

        #expect(result.termination == .exited(0))
        #expect(String(decoding: result.standardOutput, as: UTF8.self) == "")
        #expect(result.standardError.isEmpty)
    }

    @Test("a child given bytes on its input inherits only its three descriptors, and reads the bytes")
    func inputInheritsNothing() async throws {
        let leaked = try Leaked()
        defer { leaked.release() }
        let bytes = Data("LVRG-TOKEN-0a1b2c3d4e5f\n".utf8)

        let child = try await Subprocess.start(request(leaked.descriptors), input: bytes)
        defer { child.stop() }
        let result = await child.wait()

        #expect(result.succeeded)
        #expect(result.standardOutput == bytes)
    }

    @Test("a session inherits only its three descriptors and still exchanges lines")
    func sessionInheritsNothing() async throws {
        let leaked = try Leaked()
        defer { leaked.release() }

        let child = try Subprocess.startSession(request(leaked.descriptors))
        defer { child.stop() }
        try await child.writeLine(Data("hello".utf8))
        let line = await child.readLine()
        child.closeInput()
        let result = await child.wait()

        #expect(line == Data("hello".utf8))
        #expect(result.succeeded)
        #expect(result.standardOutput == Data("hello\n".utf8))
    }

    @Test("a second child does not inherit the input of a first child still running")
    func siblingInputStaysWithItsChild() async throws {
        // The first child holds its input open; the second probes for the
        // parent's end of that input among the low descriptors.
        let first = try Subprocess.startSession(.init(
            executable: "/bin/cat", arguments: [], environment: [:],
            timeLimit: Patience.scaled(.seconds(30))))
        defer { first.stop() }

        let result = try await Subprocess.run(request(Array(3...64)))

        #expect(result.termination == .exited(0))
        #expect(String(decoding: result.standardOutput, as: UTF8.self) == "")
        first.closeInput()
        #expect(await first.wait().succeeded)
    }
}

/// Descriptors the parent holds open without close-on-exec: a file opened
/// for writing, both ends of a pipe, and one moved to a high number.
private struct Leaked {
    let descriptors: [Int32]

    init() throws {
        var opened: [Int32] = []
        let file = open("/dev/null", O_WRONLY)
        try #require(file >= 0)
        opened.append(file)
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        opened += ends
        let high = dup2(file, 200)
        try #require(high == 200)
        opened.append(high)
        for fd in opened {
            try #require(fcntl(fd, F_GETFD) & FD_CLOEXEC == 0)
        }
        descriptors = opened
    }

    func release() {
        for fd in descriptors { close(fd) }
    }
}
