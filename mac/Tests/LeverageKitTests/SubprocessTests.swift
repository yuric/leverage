import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// `Subprocess` is the one way the Mac side runs a child process (plan
/// CL-10, CL-23). These tests run only the system's own programs and the
/// stand-in scripts, in folders of their own.
@Suite("Subprocess")
struct SubprocessTests {
    private func standIns() throws -> (TemporaryFolder, StandInTools) {
        let folder = try TemporaryFolder(prefix: "subprocess-test")
        return (folder, try StandIns.copy(into: folder.url))
    }

    @Test("the child sees exactly the environment it is given, never the parent's")
    func allowListOnly() async throws {
        setenv("LEVERAGE_SUBPROCESS_TEST_MARKER", "lvh_madeUpMadeUpMadeUpMadeUp", 1)
        let environment = Subprocess.environment(
            allowing: ["PATH", "HOME", "NOT_SET_ANYWHERE"],
            from: ProcessInfo.processInfo.environment,
            setting: ["LEVERAGE_PROVIDER": "claude"])

        let result = try await Subprocess.run(.init(
            executable: "/usr/bin/env", arguments: [], environment: environment))

        let seen = String(decoding: result.standardOutput, as: UTF8.self)
            .split(separator: "\n")
            .compactMap { $0.split(separator: "=", maxSplits: 1).first.map(String.init) }
        #expect(Set(seen) == ["PATH", "HOME", "LEVERAGE_PROVIDER"])
        #expect(result.termination == .exited(0))
    }

    @Test("an allow-list keeps only the names it lists, and the values it sets win")
    func environmentFromAllowList() {
        let built = Subprocess.environment(
            allowing: ["HOME", "LANG"],
            from: ["HOME": "/Users/someone", "LEVERAGE_HELPER_TOKEN": "lvh_x", "PATH": "/bin"],
            setting: ["PATH": "/usr/bin:/bin"])
        #expect(built == ["HOME": "/Users/someone", "PATH": "/usr/bin:/bin"])
    }

    @Test("standard input is closed: a program that reads it ends at once")
    func standardInputClosed() async throws {
        let result = try await Subprocess.run(.init(
            executable: "/bin/cat", arguments: [], environment: [:],
            timeLimit: .seconds(20)))
        #expect(result.termination == .exited(0))
        #expect(result.standardOutput.isEmpty)
        #expect(result.endedBy == nil)
    }

    @Test("default standard input is a closed pipe (S_IFIFO), never /dev/null (S_IFCHR), and has no controlling terminal")
    func standardInputIsClosedPipeWithoutControllingTTY() async throws {
        let pipeCheck = try await Subprocess.run(.init(
            executable: "/bin/sh",
            arguments: ["-c", "test -p /dev/fd/0 && ! test -c /dev/fd/0 && echo pipe"],
            environment: ["PATH": "/usr/bin:/bin"],
            timeLimit: .seconds(10)))
        #expect(pipeCheck.termination == .exited(0))
        #expect(String(decoding: pipeCheck.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "pipe")

        #if canImport(Darwin)
        let ttyCheck = try await Subprocess.run(.init(
            executable: "/bin/sh",
            arguments: ["-c", "if (exec < /dev/tty) 2>/dev/null; then echo has-tty; else echo no-tty; fi"],
            environment: ["PATH": "/usr/bin:/bin"],
            timeLimit: .seconds(10)))
        #expect(ttyCheck.termination == .exited(0))
        #expect(String(decoding: ttyCheck.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "no-tty")
        #endif
    }

    @Test("bytes given at the start are the child's whole standard input, then end of file")
    func inputOnceThenClosed() async throws {
        let bytes = Data("LVRG-TOKEN-0a1b2c3d4e5f\n".utf8)
        let child = try await Subprocess.start(
            .init(executable: "/usr/bin/wc", arguments: ["-c"], environment: [:],
                  timeLimit: Patience.scaled(.seconds(30))),
            input: bytes)
        defer { child.stop() }

        // wc ends only at end of file, so its count proves the close.
        let result = await child.wait()
        #expect(result.succeeded)
        #expect(String(decoding: result.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "\(bytes.count)")
    }

    @Test("bytes larger than a socket's buffer still all reach a child that reads them")
    func inputLargerThanBuffer() async throws {
        let bytes = Data(repeating: 0x41, count: 1 << 20)
        let child = try await Subprocess.start(
            .init(executable: "/usr/bin/wc", arguments: ["-c"], environment: [:],
                  timeLimit: Patience.scaled(.seconds(30))),
            input: bytes)
        defer { child.stop() }

        let result = await child.wait()
        #expect(result.succeeded)
        #expect(String(decoding: result.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "\(bytes.count)")
    }

    @Test("a write to a child that never reads its input fails with how the child ended")
    func inputRefusedStopsChild() async throws {
        // More than any socket buffer holds, so the write still waits when
        // the child closes its input. Its exit comes a moment later, and is
        // waited for rather than raced with a stop of ours.
        await #expect(throws: SubprocessInputError.endedBeforeReadingInput(.exited(0))) {
            _ = try await Subprocess.start(
                .init(executable: "/bin/sh", arguments: ["-c", "exec 0<&-; exit 0"], environment: [:],
                      timeLimit: Patience.scaled(.seconds(30))),
                input: Data(repeating: 0x41, count: 4 << 20))
        }
    }

    /// A child that records its process id in `folder`, ignores a request
    /// to stop, does `first`, and then sleeps: only a forced end ends it.
    private static func stubborn(
        _ first: String = ":", in folder: TemporaryFolder, timeLimit: Duration = Patience.scaled(.seconds(30))
    ) -> SubprocessRequest {
        let script = "trap '' TERM; echo $$ > \"$1\"; \(first); : > \"$1.ready\"; while :; do /bin/sleep 1; done"
        return SubprocessRequest(
            executable: "/bin/sh", arguments: ["-c", script, "sh", folder.path("pid").path], environment: [:],
            timeLimit: timeLimit, gracePeriod: .milliseconds(300))
    }

    /// Waits until the stubborn child has done its `first`.
    private static func waitUntilReady(_ folder: TemporaryFolder) {
        let deadline = ContinuousClock.now + Patience.scaled(.seconds(30))
        while !FileManager.default.fileExists(atPath: folder.path("pid.ready").path), ContinuousClock.now < deadline {
            usleep(10_000)
        }
    }

    /// True when the stubborn child is gone: ended and reaped.
    private static func isGone(_ folder: TemporaryFolder) throws -> Bool {
        let text = try String(contentsOf: folder.path("pid"), encoding: .utf8)
        let pid = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        return kill(pid, 0) != 0 && errno == ESRCH
    }

    @Test("a child that closes its input unread and runs on is stopped, and our signal is not called its end")
    func inputClosedChildRunsOn() async throws {
        let folder = try TemporaryFolder(prefix: "subprocess-runs-on")
        defer { folder.remove() }
        let started = ContinuousClock.now
        await #expect(throws: SubprocessInputError.closedInputBeforeReading) {
            _ = try await Subprocess.start(
                Self.stubborn("exec 0<&-", in: folder), input: Data(repeating: 0x41, count: 4 << 20))
        }
        // Waited for: a caller that starts it again never overlaps it.
        #expect(try Self.isGone(folder))
        // The exit window, not the time limit.
        #expect(ContinuousClock.now - started < Patience.scaled(.seconds(15)))
        #expect(SubprocessInputError.closedInputBeforeReading.description
            == "the child closed the standard input it was started with unread, and was stopped")
    }

    /// How a blocked start of a child that never reads is ended by us.
    enum OurEnd: CaseIterable, Sendable { case cancel, timeLimit }

    @Test("a start that our cancel or time limit cuts short throws the write's own error, once the child has ended",
          arguments: OurEnd.allCases)
    func startEndedByUs(_ end: OurEnd) async throws {
        let folder = try TemporaryFolder(prefix: "subprocess-ended-by-us")
        defer { folder.remove() }
        let request = end == .timeLimit
            ? Self.stubborn(in: folder, timeLimit: .seconds(1)) : Self.stubborn(in: folder)
        let start = Task { try await Subprocess.start(request, input: Data(repeating: 0x41, count: 4 << 20)) }
        if end == .cancel {
            Self.waitUntilReady(folder)
            start.cancel()
        }
        do {
            let child = try await start.value
            child.stop()
            Issue.record("the start succeeded")
        } catch let error as SubprocessInputError {
            // Never the child's own end: the stop was ours.
            #expect(error == .writeFailed(errno: EPIPE) || error == .closed, "\(error)")
        }
        #expect(try Self.isGone(folder))
    }

    @Test("a session exchanges one line at a time until its input is closed")
    func sessionExchangesLines() async throws {
        let child = try Subprocess.startSession(.init(
            executable: "/bin/cat", arguments: [], environment: [:],
            timeLimit: Patience.scaled(.seconds(30))))
        defer { child.stop() }

        for text in ["first request", "", "third request"] {
            let line = Data(text.utf8)
            try await child.writeLine(line)
            try #require(await child.readLine() == line)
        }
        child.closeInput()
        child.closeInput()
        await #expect(throws: (any Error).self) {
            try await child.writeLine(Data("after close".utf8))
        }

        #expect(await child.readLine() == nil)
        let result = await child.wait()
        #expect(result.succeeded)
        #expect(result.standardOutput == Data("first request\n\nthird request\n".utf8))
    }

    @Test("a session's first line is in its input before it is returned, ahead of every later line")
    func sessionFirstLine() async throws {
        let child = try Subprocess.startSession(.init(
            executable: "/bin/cat", arguments: [], environment: [:],
            timeLimit: Patience.scaled(.seconds(30))), firstLine: Data("first".utf8))
        defer { child.stop() }

        try await child.writeLine(Data("second".utf8))
        child.closeInput()
        let result = await child.wait()
        #expect(result.standardOutput == Data("first\nsecond\n".utf8))

        #expect(throws: SubprocessInputError.invalidLine) {
            try Subprocess.startSession(.init(
                executable: "/bin/cat", arguments: [], environment: [:],
                timeLimit: Patience.scaled(.seconds(30))), firstLine: Data("two\nlines".utf8))
        }
    }

    @Test("a first line over 4096 bytes is refused before anything starts; 4096 bytes is taken")
    func sessionFirstLineLimit() async throws {
        #expect(Subprocess.firstLineLimit == 4096)
        #expect(throws: SubprocessInputError.invalidLine) {
            try Subprocess.startSession(.init(
                executable: "/bin/cat", arguments: [], environment: [:],
                timeLimit: Patience.scaled(.seconds(30))), firstLine: Data(repeating: 0x61, count: 4097))
        }
        let child = try Subprocess.startSession(.init(
            executable: "/bin/cat", arguments: [], environment: [:],
            timeLimit: Patience.scaled(.seconds(30))), firstLine: Data(repeating: 0x61, count: 4096))
        child.closeInput()
        #expect(await child.wait().standardOutput.count == 4097)
    }

    /// Waits, without reaping it, until the child has exited.
    private static func waitUntilExited(_ child: RunningSubprocess) {
        var info = siginfo_t()
        while waitid(P_PID, id_t(child.processID), &info, WEXITED | WNOWAIT) != 0 && errno == EINTR {}
    }

    @Test("a child that ends before its first line is written is reported by how it ended, not by the write")
    func sessionFirstLineAfterChildEnded() async throws {
        // The child never reads its input; the write comes only once it has
        // exited, so it always meets a closed peer.
        let request = SubprocessRequest(
            executable: "/bin/sh", arguments: ["-c", "exit 7"], environment: [:],
            timeLimit: Patience.scaled(.seconds(30)))
        #expect(throws: SubprocessInputError.endedBeforeReadingInput(.exited(7))) {
            _ = try Subprocess.startSession(request, firstLine: Data("first".utf8), beforeWriting: Self.waitUntilExited)
        }
        #expect(SubprocessInputError.endedBeforeReadingInput(.exited(7)).description
            == "the child ended (exit 7) before it read the standard input it was started with")
    }

    @Test("a child that closed its input and is then ended by our time limit is not reported as ending by itself")
    func timeLimitWithinTheExitWindow() async throws {
        // The write fails at once; the time limit's signal ends the child,
        // in the end by force, within the exit window.
        let folder = try TemporaryFolder(prefix: "subprocess-time-limit")
        defer { folder.remove() }
        do {
            let child = try await Subprocess.start(
                Self.stubborn("exec 0<&-", in: folder, timeLimit: .milliseconds(500)),
                input: Data(repeating: 0x41, count: 4 << 20), exitWindow: Patience.scaled(.seconds(30)))
            child.stop()
            Issue.record("the start succeeded")
        } catch let error as SubprocessInputError {
            #expect(error == .writeFailed(errno: EPIPE) || error == .closed, "\(error)")
        }
        #expect(try Self.isGone(folder))
    }

    @Test("a cancel while a start waits for a child that closed its input is thrown as the cancel, once the child has ended")
    func cancelWithinTheExitWindow() async throws {
        let folder = try TemporaryFolder(prefix: "subprocess-closed-input")
        defer { folder.remove() }
        // The window is as patient as the test: the cancel lands within it
        // however slow the run.
        let request = Self.stubborn("exec 0<&-", in: folder)
        let start = Task {
            try await Subprocess.start(
                request, input: Data(repeating: 0x41, count: 4 << 20), exitWindow: Patience.scaled(.seconds(30)))
        }
        // The child has closed its input, so the write fails and the start
        // enters its exit window.
        Self.waitUntilReady(folder)
        try await Task.sleep(for: Patience.scaled(.milliseconds(500)))
        start.cancel()
        await #expect(throws: CancellationError.self) { _ = try await start.value }
        #expect(try Self.isGone(folder))
    }

    @Test("a session whose child closed its input unread and runs on is stopped and has ended when the start throws")
    func sessionInputClosedChildRunsOn() throws {
        let folder = try TemporaryFolder(prefix: "subprocess-session-runs-on")
        defer { folder.remove() }
        #expect(throws: SubprocessInputError.closedInputBeforeReading) {
            _ = try Subprocess.startSession(
                Self.stubborn("exec 0<&-", in: folder), firstLine: Data("first".utf8),
                exitWindow: .milliseconds(300), beforeWriting: { _ in Self.waitUntilReady(folder) })
        }
        #expect(try Self.isGone(folder))
    }

    @Test("a session whose child closed its input and is then ended by our time limit is not reported as ending by itself")
    func sessionTimeLimitWithinTheExitWindow() throws {
        let folder = try TemporaryFolder(prefix: "subprocess-session-time-limit")
        defer { folder.remove() }
        do {
            let child = try Subprocess.startSession(
                Self.stubborn("exec 0<&-", in: folder, timeLimit: .seconds(1)), firstLine: Data("first".utf8),
                exitWindow: Patience.scaled(.seconds(30)), beforeWriting: { _ in Self.waitUntilReady(folder) })
            child.stop()
            Issue.record("the start succeeded")
        } catch let error as SubprocessInputError {
            // The write's own error, never the child's end; `closed` on a
            // run so slow that the time limit came before the write.
            #expect(error == .writeFailed(errno: EPIPE) || error == .closed, "\(error)")
        }
        #expect(try Self.isGone(folder))
    }

    @Test("a session that our stop ends before its first line is written throws the write's own error, once the child has ended")
    func sessionStoppedBeforeWriting() throws {
        let folder = try TemporaryFolder(prefix: "subprocess-session-stopped")
        defer { folder.remove() }
        #expect(throws: SubprocessInputError.closed) {
            _ = try Subprocess.startSession(
                Self.stubborn(in: folder), firstLine: Data("first".utf8),
                beforeWriting: { child in
                    Self.waitUntilReady(folder)
                    child.stop()
                })
        }
        #expect(try Self.isGone(folder))
    }

    @Test("a stop that comes once the child has exited by itself is not its end: the result is the child's own")
    func stopAfterExitIsNotItsEnd() async throws {
        // What it left in its group keeps its outputs open, so its result
        // is not ready when the stop comes.
        let child = try Subprocess.start(.init(
            executable: "/bin/sh", arguments: ["-c", "/bin/sleep 30 & exit 5"], environment: [:],
            timeLimit: Patience.scaled(.seconds(30))))
        Self.waitUntilExited(child)
        child.stop()
        let result = await child.wait()
        #expect(result.termination == .exited(5))
        #expect(result.endedBy == nil)
    }

    @Test("bytes written to a child's input are zeroed where they are, with no copy left behind")
    func writtenBytesAreZeroedInPlace() async throws {
        let child = try Subprocess.startSession(.init(
            executable: "/bin/cat", arguments: [], environment: [:], timeLimit: Patience.scaled(.seconds(30))))
        defer { child.stop() }
        let text = String(repeating: "made-up-secret-", count: 20) + "\n"
        let bytes = SecretBytes(Data(text.utf8))
        let before = bytes.bytes.withUnsafeBytes { UInt(bitPattern: $0.baseAddress) }
        try await child.writeInput(bytes)
        // Zeroed by the time the write returns, and in the same buffer: a
        // second holder of it would have made the zeroing copy it.
        #expect(bytes.bytes.count == text.utf8.count)
        #expect(bytes.bytes.allSatisfy { $0 == 0 })
        #expect(bytes.bytes.withUnsafeBytes { UInt(bitPattern: $0.baseAddress) } == before)
        #expect(await child.readLine() == Data(text.utf8.dropLast()))
    }

    @Test("a child that reads its first line and then ends was given the line, and its own end is its result")
    func sessionFirstLineThenChildEnds() async throws {
        let child = try Subprocess.startSession(.init(
            executable: "/bin/sh", arguments: ["-c", "IFS= read -r line; [ \"$line\" = first ] || exit 9; exit 0"],
            environment: [:], timeLimit: Patience.scaled(.seconds(30))), firstLine: Data("first".utf8))
        defer { child.stop() }
        let result = await child.wait()
        #expect(result.termination == .exited(0))
        #expect(result.endedBy == nil)
    }

    @Test("a child that reads the input it was started with and then ends has its own end as its result")
    func inputThenChildEnds() async throws {
        let child = try await Subprocess.start(.init(
            executable: "/bin/sh", arguments: ["-c", "IFS= read -r line; [ \"$line\" = seat ] || exit 9; exit 0"],
            environment: [:], timeLimit: Patience.scaled(.seconds(30))), input: Data("seat\n".utf8))
        defer { child.stop() }
        let result = await child.wait()
        #expect(result.termination == .exited(0))
        #expect(result.endedBy == nil)
    }

    @Test("a secret is framed as one line only when it is text with no control character")
    func framedSecretLine() throws {
        #expect(try StandardInputLine.framed("lvs_madeUp") == Data("lvs_madeUp\n".utf8))
        #expect(throws: StandardInputLine.Failure.empty) { try StandardInputLine.framed("") }
        for bad in ["a\nb", "a\rb", "tab\there", "del\u{7F}", "nul\u{0}"] {
            #expect(throws: StandardInputLine.Failure.notText) { try StandardInputLine.framed(bad) }
        }
    }

    @Test("a refused line leaves the session ready for the next write")
    func sessionRefusesEmbeddedNewlines() async throws {
        let child = try Subprocess.startSession(.init(
            executable: "/bin/cat", arguments: [], environment: [:],
            timeLimit: Patience.scaled(.seconds(30))))
        defer { child.stop() }

        for text in ["first\nsecond", "first\rsecond"] {
            await #expect(throws: (any Error).self) {
                try await child.writeLine(Data(text.utf8))
            }
        }
        try await child.writeLine(Data("valid".utf8))
        child.closeInput()
        let result = await child.wait()

        #expect(result.succeeded)
        #expect(result.standardOutput == Data("valid\n".utf8))
        #expect(await child.readLine() == Data("valid".utf8))
        #expect(await child.readLine() == nil)
    }

    @Test("a session inherits only its allow-listed environment")
    func sessionAllowListOnly() async throws {
        let environment = Subprocess.environment(
            allowing: ["LEVERAGE_SESSION_ALLOWED"],
            from: ["LEVERAGE_SESSION_ALLOWED": "allowed", "LEVERAGE_SESSION_OMITTED": "omitted"],
            setting: ["LEVERAGE_SESSION_SET": "set"])
        let child = try Subprocess.startSession(.init(
            executable: "/usr/bin/env", arguments: [], environment: environment,
            timeLimit: Patience.scaled(.seconds(30))))
        defer { child.stop() }

        let result = await child.wait()
        let seen = String(decoding: result.standardOutput, as: UTF8.self).split(separator: "\n")
        #expect(result.succeeded)
        #expect(Set(seen) == ["LEVERAGE_SESSION_ALLOWED=allowed", "LEVERAGE_SESSION_SET=set"])
    }

    @Test("a child that closed its input makes a write fail without ending the parent")
    func sessionChildClosesInput() async throws {
        let child = try Subprocess.startSession(.init(
            executable: "/bin/sh",
            arguments: ["-c", "exec 0<&-; printf 'ready\\n'; exec /bin/sleep \"$1\"", "sh",
                        String(Int(Patience.seconds(30).rounded(.up)))],
            environment: [:], timeLimit: Patience.scaled(.seconds(30))))
        defer { child.stop() }
        try #require(await child.readLine() == Data("ready".utf8))

        await #expect(throws: SubprocessInputError.writeFailed(errno: EPIPE)) {
            try await child.writeLine(Data("request".utf8))
        }
        child.stop()
        #expect(await child.wait().endedBy == .stop)
    }

    @Test("stopping or timing out a session ends its process group", arguments: [SubprocessEnd.stop, .timeLimit])
    func sessionEndsTheGroup(_ reason: SubprocessEnd) async throws {
        // The shell reports the sleeping child's id and reaps it after the group receives TERM.
        let script = """
            /bin/sleep "$1" &
            child=$!
            trap 'wait "$child"; exit' TERM
            printf '%s\\n' "$child"
            wait "$child"
            """
        let waitSeconds = String(Int(Patience.seconds(30).rounded(.up)))
        let child = try Subprocess.startSession(.init(
            executable: "/bin/sh", arguments: ["-c", script, "sh", waitSeconds], environment: [:],
            timeLimit: reason == .timeLimit ? .seconds(2) : Patience.scaled(.seconds(30))))
        defer { child.stop() }

        let line = try #require(await child.readLine())
        let grandchild = try #require(Int32(String(decoding: line, as: UTF8.self)))
        try #require(grandchild > 0)
        if reason == .stop { child.stop() }
        let result = await child.wait()

        #expect(result.endedBy == reason)
        #expect(await child.readLine() == nil)
        #expect(await gone(grandchild, timeoutSeconds: Patience.seconds(5)))
        #expect(await gone(child.processID, timeoutSeconds: Patience.seconds(5)))
    }

    @Test("session reads preserve complete lines through EOF and truncation", arguments: [8, 30])
    func sessionReadsOnlyCompleteLines(_ limit: Int) async throws {
        let truncated = limit == 8
        let output = truncated ? "first\nsecond\n" : "first\nsecond"
        let child = try Subprocess.startSession(.init(
            executable: "/bin/sh", arguments: ["-c", "printf '%s' \"$1\"", "sh", output], environment: [:],
            timeLimit: Patience.scaled(.seconds(30)), maximumOutputBytes: limit))
        defer { child.stop() }

        let result = await child.wait()
        #expect(result.succeeded)
        #expect(result.outputTruncated == truncated)
        #expect(result.standardOutput == Data(output.utf8.prefix(limit)))
        #expect(await child.readLine() == Data("first".utf8))
        #expect(await child.readLine() == nil)
    }

    @Test("both outputs are read while the child runs: 1 MiB on each comes back whole")
    func largeOutputs() async throws {
        let (folder, tools) = try standIns()
        defer { folder.remove() }

        let result = try await Subprocess.run(.init(
            executable: tools.file("big_output.sh").path, arguments: [],
            environment: ["PATH": "/usr/bin:/bin"], timeLimit: .seconds(60)))

        #expect(result.termination == .exited(0))
        #expect(result.standardOutput.count == 1_048_576)
        #expect(result.standardError.count == 1_048_576)
        #expect(Set(result.standardOutput) == [UInt8(ascii: "a")])
        #expect(Set(result.standardError) == [UInt8(ascii: "b")])
    }

    @Test("the exit code, the working folder and the arguments are the child's")
    func exitCodeFolderArguments() async throws {
        let folder = try TemporaryFolder(prefix: "subprocess-cwd")
        defer { folder.remove() }

        let result = try await Subprocess.run(.init(
            executable: "/bin/sh", arguments: ["-c", "pwd; echo \"$1\"; exit 3", "sh", "one two"],
            environment: ["PATH": "/usr/bin:/bin"], workingDirectory: folder.url.path))

        #expect(result.termination == .exited(3))
        #expect(String(decoding: result.standardOutput, as: UTF8.self)
            == "\(folder.url.path)\none two\n")
    }

    @Test("the time limit ends the child and the sleeping grandchild it started")
    func timeLimitEndsTheGroup() async throws {
        let (folder, tools) = try standIns()
        defer { folder.remove() }
        let pidFile = folder.path("grandchild.pid")
        let started = Date()

        // The limit leaves the script time to start its grandchild and write
        // its id even when the whole package's tests start processes at once.
        let result = try await Subprocess.run(.init(
            executable: tools.file("sleeping_grandchild.sh").path, arguments: [pidFile.path],
            environment: ["PATH": "/usr/bin:/bin"], timeLimit: .seconds(15)))

        #expect(result.endedBy == .timeLimit)
        #expect(result.termination == .signaled(SIGTERM))
        #expect(Date().timeIntervalSince(started) < 40)
        let grandchild = try #require(try readPID(pidFile))
        #expect(await gone(grandchild))
    }

    @Test("a stop asks first, then forces a child that ignores the request")
    func stopForcesAfterGrace() async throws {
        let folder = try TemporaryFolder(prefix: "subprocess-test")
        defer { folder.remove() }
        let ready = folder.path("ready.pid")
        // The child says it is ready only once it ignores the request, so the
        // stop never reaches a shell that has not set its trap yet.
        let child = try Subprocess.start(.init(
            executable: "/bin/sh",
            arguments: ["-c", "trap '' TERM; echo $$ > \"$0.tmp\" && mv \"$0.tmp\" \"$0\"; sleep 600", ready.path],
            environment: ["PATH": "/usr/bin:/bin"], gracePeriod: .milliseconds(500)))
        _ = try await waitForPID(ready)

        child.stop()
        let result = await child.wait()

        #expect(result.endedBy == .stop)
        #expect(result.termination == .signaled(SIGKILL))
        #expect(await gone(child.processID))
    }

    @Test("a stop ends the child and the sleeping grandchild it started")
    func stopEndsTheGroup() async throws {
        let (folder, tools) = try standIns()
        defer { folder.remove() }
        let pidFile = folder.path("grandchild.pid")

        let child = try Subprocess.start(.init(
            executable: tools.file("sleeping_grandchild.sh").path, arguments: [pidFile.path],
            environment: ["PATH": "/usr/bin:/bin"]))
        let grandchild = try await waitForPID(pidFile)
        child.stop()
        let result = await child.wait()

        #expect(result.endedBy == .stop)
        #expect(await gone(grandchild))
        #expect(await gone(child.processID))
    }

    @Test("what the child leaves running in its group when it exits is ended")
    func leftoversAreEnded() async throws {
        let started = Date()
        let result = try await Subprocess.run(.init(
            executable: "/bin/sh", arguments: ["-c", "sleep 600 & echo $!"],
            environment: ["PATH": "/usr/bin:/bin"], timeLimit: .seconds(60)))

        #expect(result.termination == .exited(0))
        #expect(result.endedBy == nil)
        #expect(Date().timeIntervalSince(started) < 15)
        let text = String(decoding: result.standardOutput, as: UTF8.self)
        let leftover = try #require(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(await gone(leftover))
    }

    @Test("cancelling the task that waits stops the child")
    func cancellationStops() async throws {
        let task = Task {
            try await Subprocess.run(.init(
                executable: "/bin/sleep", arguments: ["600"], environment: [:]))
        }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let result = try await task.value
        #expect(result.endedBy == .stop)
    }

    @Test("a relative or missing program is refused before anything starts")
    func refusedPrograms() {
        #expect(throws: SubprocessError.notAbsolute("sh")) {
            try Subprocess.start(.init(executable: "sh", arguments: [], environment: [:]))
        }
        #expect(throws: SubprocessError.notExecutable("/no/such/program")) {
            try Subprocess.start(.init(
                executable: "/no/such/program", arguments: [], environment: [:]))
        }
    }

    @Test("output past the limit is dropped and the result says so")
    func outputLimit() async throws {
        let result = try await Subprocess.run(.init(
            executable: "/bin/sh", arguments: ["-c", "head -c 5000 /dev/zero"],
            environment: ["PATH": "/usr/bin:/bin"], maximumOutputBytes: 1000))
        #expect(result.standardOutput.count == 1000)
        #expect(result.outputTruncated)
    }
}

private func readPID(_ file: URL) throws -> Int32? {
    Int32(try String(contentsOf: file, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines))
}

private func waitForPID(_ file: URL) async throws -> Int32 {
    for _ in 0..<900 {
        if let pid = try? readPID(file) { return pid }
        try await Task.sleep(for: .milliseconds(50))
    }
    throw CocoaError(.fileReadNoSuchFile)
}

/// True once no process has this id. Give an orphan's new parent time
/// to reap it, five seconds by default.
private func gone(_ pid: Int32, timeoutSeconds: Double = 5) async -> Bool {
    for _ in 0..<Int((timeoutSeconds * 20).rounded(.up)) {
        if kill(pid, 0) != 0 && errno == ESRCH { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return false
}
