import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// The one way the Mac side runs a child process (plan CL-10, CL-23): the
// environment is exactly the one given, built from an allow-list and never
// the parent's. Standard input is an immediate-EOF pipe unless started as a
// session or with bytes to read once, so CLI tools detect non-TTY input
// (`S_IFIFO`, not `/dev/null` `S_IFCHR`). The child inherits no other
// descriptor than its standard input, output and error.
// On Darwin, the child starts its own session and process group without a
// controlling terminal (`POSIX_SPAWN_SETSID`), so interactive tools never read
// or open `/dev/tty`. Both outputs are read while it runs, so output larger
// than a pipe's buffer cannot stall it. A time limit or a stop ends the group,
// first asking (SIGTERM) and then forcing (SIGKILL). When the child exits,
// whatever it left running in its group is ended the same way.
//
// Built on posix_spawn, which exists on macOS and Linux, so the helper and
// the runner build for the Linux end-to-end job too. A process that leaves
// the group (setsid) is out of reach; no tool the runner drives is known to.

/// What to run.
public struct SubprocessRequest: Sendable {
    /// An absolute path: nothing is looked up in a `PATH`.
    public var executable: String
    public var arguments: [String]
    /// The child's whole environment. Build it with
    /// `Subprocess.environment(allowing:from:setting:)`.
    public var environment: [String: String]
    public var workingDirectory: String?
    /// When it passes, the child's group is ended and the result says
    /// `endedBy: .timeLimit`.
    public var timeLimit: Duration?
    /// How long a request to end (SIGTERM) is given before it is forced.
    public var gracePeriod: Duration
    /// Output past this many bytes, on each of the two outputs, is read
    /// and dropped.
    public var maximumOutputBytes: Int

    public init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String? = nil,
        timeLimit: Duration? = nil,
        gracePeriod: Duration = .seconds(5),
        maximumOutputBytes: Int = 64 << 20
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.timeLimit = timeLimit
        self.gracePeriod = gracePeriod
        self.maximumOutputBytes = maximumOutputBytes
    }
}

/// How the child ended.
public enum SubprocessTermination: Equatable, Sendable {
    case exited(Int32)
    case signaled(Int32)
}

/// Why Leverage ended the child, when it did.
public enum SubprocessEnd: Equatable, Sendable {
    case timeLimit
    case stop
}

public struct SubprocessResult: Equatable, Sendable {
    public let termination: SubprocessTermination
    public let standardOutput: Data
    public let standardError: Data
    /// Nil when the child ended by itself.
    public let endedBy: SubprocessEnd?
    /// True when either output passed `maximumOutputBytes`.
    public let outputTruncated: Bool

    /// Exited 0 by itself.
    public var succeeded: Bool { termination == .exited(0) && endedBy == nil }
}

public enum SubprocessError: Error, Equatable, Sendable {
    case notAbsolute(String)
    case notExecutable(String)
    /// A system call failed before the child started, with its errno.
    case startFailed(call: String, errno: Int32)
}

public enum SubprocessInputError: Error, Equatable, Sendable {
    case closed
    case invalidLine
    case writeFailed(errno: Int32)
    /// The child ended by itself before it read the standard input it was
    /// started with; this is how it ended.
    case endedBeforeReadingInput(SubprocessTermination)
    /// The child closed the standard input it was started with unread and
    /// went on running, so Leverage stopped it.
    case closedInputBeforeReading
}

extension SubprocessInputError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .closed: "standard input is closed"
        case .invalidLine: "the line is not one line of text"
        case .writeFailed(let code): "writing to standard input failed (errno \(code))"
        case .endedBeforeReadingInput(.exited(let code)):
            "the child ended (exit \(code)) before it read the standard input it was started with"
        case .endedBeforeReadingInput(.signaled(let signal)):
            "the child ended (signal \(signal)) before it read the standard input it was started with"
        case .closedInputBeforeReading:
            "the child closed the standard input it was started with unread, and was stopped"
        }
    }
}

public enum Subprocess {
    /// An environment of exactly the `allowing` names that `source` has, and
    /// then the `setting` values, which win.
    public static func environment(
        allowing names: [String],
        from source: [String: String],
        setting values: [String: String] = [:]
    ) -> [String: String] {
        var built: [String: String] = [:]
        for name in names {
            if let value = source[name] { built[name] = value }
        }
        built.merge(values) { _, set in set }
        return built
    }

    /// Starts the child. Its result comes from `wait()`.
    public static func start(_ request: SubprocessRequest) throws -> RunningSubprocess {
        try RunningSubprocess(request)
    }

    /// Starts a child with line-oriented standard input and output. It shares
    /// the same process group, time limit and output caps as `start`.
    public static func startSession(_ request: SubprocessRequest) throws -> RunningSubprocess {
        try RunningSubprocess(request, keepsInputOpen: true)
    }

    /// The longest first line `startSession(_:firstLine:)` writes, in
    /// bytes without its LF; the helper reads its token line within it.
    public static let firstLineLimit = 4 * 1024

    /// Starts a session whose standard input begins with `firstLine` and its
    /// LF, written before this returns, so no later line can come before
    /// it: how a parent hands a secret to a child without putting it in the
    /// child's environment or arguments. A line holding CR or LF, or longer
    /// than `firstLineLimit`, is refused before anything starts; a failed
    /// write stops the child and waits for it to end. A child that closed
    /// its input first is reported by how it ended
    /// (`endedBeforeReadingInput`), or, when it went on running and was
    /// stopped, as `closedInputBeforeReading`.
    /// The line is zeroed once written, before any wait; a caller that
    /// passes it with `consume` keeps no copy of its own.
    ///
    /// It never suspends, so an actor that calls it is not entered by
    /// anything else between its start and its return. A failed write
    /// blocks the calling thread until the child has ended: for at most
    /// the exit window and then the request's grace period.
    public static func startSession(
        _ request: SubprocessRequest, firstLine: consuming Data
    ) throws -> RunningSubprocess {
        try startSession(request, firstLine: firstLine, beforeWriting: { _ in })
    }

    /// `beforeWriting` runs between the start and the write: a test orders
    /// the child's end, or a stop of ours, before the write with it.
    static func startSession(
        _ request: SubprocessRequest, firstLine: consuming Data,
        exitWindow: Duration = RunningSubprocess.closedInputExitWindow,
        beforeWriting: (RunningSubprocess) -> Void
    ) throws -> RunningSubprocess {
        var line = consume firstLine
        defer { line.resetBytes(in: 0..<line.count) }
        guard line.count <= firstLineLimit, !line.contains(0x0A), !line.contains(0x0D) else {
            throw SubprocessInputError.invalidLine
        }
        let child = try RunningSubprocess(request, keepsInputOpen: true)
        beforeWriting(child)
        // The line and its LF are sent as they are, never copied into a
        // larger buffer that would leave the line behind unzeroed.
        let written = Result {
            try child.writeInputNow(line)
            try child.writeInputNow(Data([0x0A]))
        }
        line.resetBytes(in: 0..<line.count)
        if case .failure(let error) = written {
            throw child.failedSessionStart(error, exitWindow: exitWindow)
        }
        return child
    }

    /// Starts the child with `input` as the whole of its standard input:
    /// the bytes are written once and the input is closed at once, so the
    /// child reads them and then end of file. The bytes are never logged
    /// and not kept once written. A failed write is reported as
    /// `startSession(_:firstLine:)` reports it, and a cancel meanwhile is
    /// thrown as `CancellationError` once the child has ended. The bytes
    /// are zeroed where they are once written, before any wait; a caller
    /// that passes them with `consume` keeps no copy of its own.
    public static func start(_ request: SubprocessRequest, input: consuming Data) async throws -> RunningSubprocess {
        try await start(request, input: input, exitWindow: RunningSubprocess.closedInputExitWindow)
    }

    /// `exitWindow` is how long a child that closed its input is given to
    /// be seen exiting: a test whose cancel must land within it makes it
    /// as patient as the test.
    static func start(
        _ request: SubprocessRequest, input: consuming Data, exitWindow: Duration
    ) async throws -> RunningSubprocess {
        let bytes = SecretBytes(consume input)
        // For a start that throws before the write.
        defer { bytes.zero() }
        let child = try RunningSubprocess(request, keepsInputOpen: true)
        do {
            try await child.writeInput(bytes)
        } catch {
            throw await child.failedStart(error, exitWindow: exitWindow)
        }
        child.closeInput()
        return child
    }

    /// Runs the child to its end. Cancelling the calling task stops it.
    public static func run(_ request: SubprocessRequest) async throws -> SubprocessResult {
        let child = try start(request)
        return await withTaskCancellationHandler {
            await child.wait()
        } onCancel: {
            child.stop()
        }
    }
}

/// Bytes that are zeroed where they are. They are held by reference, so a
/// block that takes them to another thread holds no reference of its own
/// to their buffer: such a reference would make zeroing them zero a copy
/// and leave the buffer itself to be freed unzeroed.
final class SecretBytes: @unchecked Sendable {
    // Read and zeroed by one thread at a time: the writer's, then the
    // owner's once the write has returned.
    private(set) var bytes: Data

    init(_ bytes: consuming Data) { self.bytes = consume bytes }

    func zero() { bytes.resetBytes(in: 0..<bytes.count) }
}

/// A started child process.
public final class RunningSubprocess: @unchecked Sendable {
    public let processID: pid_t

    private let request: SubprocessRequest
    private let lock = NSLock()
    // Guarded by `lock`.
    private var reaped = false
    private var endedBy: SubprocessEnd?
    private var result: SubprocessResult?
    private var waiters: [CheckedContinuation<SubprocessResult, Never>] = []
    // Set once the child has exited, before its outputs are drained.
    private var exited = false
    // Left once `result` is set.
    private let ended = DispatchGroup()

    private let output: PipeReader
    private let error: PipeReader
    private let input: SessionInput?

    fileprivate init(_ request: SubprocessRequest, keepsInputOpen: Bool = false) throws {
        guard request.executable.hasPrefix("/") else {
            throw SubprocessError.notAbsolute(request.executable)
        }
        var info = stat()
        guard stat(request.executable, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              access(request.executable, X_OK) == 0 else {
            throw SubprocessError.notExecutable(request.executable)
        }
        self.request = request

        let outPipe = try makePipe()
        let errPipe: (read: Int32, write: Int32)
        do {
            errPipe = try makePipe()
        } catch {
            close(outPipe.read); close(outPipe.write)
            throw error
        }
        let spawned: pid_t
        var inputPair: (parent: Int32, child: Int32)?
        var closedInputRead: Int32?
        do {
            if keepsInputOpen {
                inputPair = try makeInputPair()
            } else {
                let pipe = try makePipe()
                close(pipe.write)
                closedInputRead = pipe.read
            }
            let stdinFD = inputPair?.child ?? closedInputRead!
            spawned = try spawn(request, stdin: stdinFD, stdout: outPipe.write, stderr: errPipe.write)
        } catch {
            if let inputPair {
                close(inputPair.parent)
                close(inputPair.child)
            }
            if let closedInputRead { close(closedInputRead) }
            for fd in [outPipe.read, outPipe.write, errPipe.read, errPipe.write] { close(fd) }
            throw error
        }
        if let inputPair { close(inputPair.child) }
        if let closedInputRead { close(closedInputRead) }
        close(outPipe.write)
        close(errPipe.write)
        processID = spawned
        input = inputPair.map { SessionInput(fd: $0.parent) }
        output = PipeReader(fd: outPipe.read, limit: request.maximumOutputBytes)
        error = PipeReader(fd: errPipe.read, limit: request.maximumOutputBytes)

        if let limit = request.timeLimit {
            DispatchQueue.global().asyncAfter(deadline: .now() + limit.dispatchInterval) { [weak self] in
                self?.end(because: .timeLimit)
            }
        }
        ended.enter()
        let monitor = Thread { [self] in monitorUntilReaped() }
        monitor.name = "Subprocess \(spawned)"
        monitor.start()
    }

    /// Ends the child and everything in its group: asks, then forces after
    /// the grace period. The result says `endedBy: .stop`.
    public func stop() {
        end(because: .stop)
    }

    /// How long a child whose start-up input met a closed peer is given to
    /// be seen exiting: a peer closed by the child's exit is seen at once.
    static let closedInputExitWindow: Duration = .seconds(2)

    /// The error a start whose input could not be written throws. The
    /// child closed its input, and no stop or time limit of ours did, when
    /// the write met a closed peer (EPIPE, ECONNRESET) or found ours closed
    /// once the child had exited (`closed`). A child seen exiting within
    /// `exitWindow`, with no stop or time limit of ours by then, is
    /// reported by its own end; one still running is stopped and reported
    /// as such, never by our signal. A cancel meanwhile stops it and is
    /// thrown as `CancellationError`. Any other failure, or one our own
    /// stop or time limit caused, stops the child and is thrown as it was.
    /// Whichever it is, the child has ended when this returns, so a caller
    /// that starts it again never overlaps it; the stop bounds that wait
    /// by the grace period. SIGPIPE is never raised: the socket suppresses
    /// it.
    fileprivate func failedStart(_ error: Error, exitWindow: Duration) async -> Error {
        guard inputClosedByChild(error) else {
            stop()
            _ = await wait()
            return error
        }
        let deadline = ContinuousClock.now + exitWindow
        while !lock.withLock({ exited }), ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
        }
        if Task.isCancelled {
            stop()
            _ = await wait()
            return CancellationError()
        }
        let (didExit, endedByUs) = lock.withLock { (exited, endedBy != nil) }
        guard didExit, !endedByUs else {
            // Still running, or our time limit came within the window: the
            // end is ours either way, and the write's error says so then.
            stop()
            _ = await wait()
            return endedByUs ? error : SubprocessInputError.closedInputBeforeReading
        }
        // Its monitor ends what it left in its group, as for any exit.
        return SubprocessInputError.endedBeforeReadingInput(await wait().termination)
    }

    /// `failedStart` for a session's first line: the same error, on the
    /// calling thread, which waits where `failedStart` suspends. No task
    /// is asked about a cancel: nothing here suspends for one to end.
    fileprivate func failedSessionStart(_ error: Error, exitWindow: Duration) -> Error {
        guard inputClosedByChild(error) else {
            stop()
            _ = waitOnThisThread()
            return error
        }
        let deadline = ContinuousClock.now + exitWindow
        while !lock.withLock({ exited }), ContinuousClock.now < deadline {
            usleep(5000)
        }
        let (didExit, endedByUs) = lock.withLock { (exited, endedBy != nil) }
        guard didExit, !endedByUs else {
            stop()
            _ = waitOnThisThread()
            return endedByUs ? error : SubprocessInputError.closedInputBeforeReading
        }
        return SubprocessInputError.endedBeforeReadingInput(waitOnThisThread().termination)
    }

    /// True when the child, and no stop or time limit of ours, closed the
    /// input a write of `error` met.
    private func inputClosedByChild(_ error: Error) -> Bool {
        switch error as? SubprocessInputError {
        case .closed?, .writeFailed(EPIPE)?, .writeFailed(ECONNRESET)?:
            return lock.withLock { endedBy == nil }
        default:
            return false
        }
    }

    /// Sends one line to a session, appending the terminating LF. The
    /// bytes supplied by the caller must contain neither CR nor LF.
    public func writeLine(_ line: Data) async throws {
        guard input != nil else { throw SubprocessInputError.closed }
        guard !line.contains(0x0A), !line.contains(0x0D) else {
            throw SubprocessInputError.invalidLine
        }
        var framed = line
        framed.append(0x0A)
        try await writeInput(SecretBytes(consume framed))
    }

    /// Writes `bytes` to the child's standard input before returning, ahead
    /// of anything written after.
    fileprivate func writeInputNow(_ bytes: Data) throws {
        guard let input else { throw SubprocessInputError.closed }
        try input.writeNow(bytes)
    }

    /// Writes `bytes` to the child's standard input as they are, and zeroes
    /// them where they are once written or refused.
    func writeInput(_ bytes: SecretBytes) async throws {
        guard let input else {
            bytes.zero()
            throw SubprocessInputError.closed
        }
        try await withTaskCancellationHandler {
            try await input.write(bytes)
        } onCancel: {
            stop()
        }
    }

    /// Reads the next complete stdout line without its LF. EOF and the output
    /// cap discard any unfinished line. Cancelling the call stops the session.
    public func readLine() async -> Data? {
        guard input != nil else { return nil }
        return await withTaskCancellationHandler {
            await output.readLine()
        } onCancel: {
            stop()
        }
    }

    /// Delivers EOF to the session. Call after awaiting any final write.
    public func closeInput() { input?.finish() }

    /// The result, once the child has ended and its outputs are read.
    public func wait() async -> SubprocessResult {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    /// `wait()` for a caller that cannot suspend: blocks its thread.
    private func waitOnThisThread() -> SubprocessResult {
        ended.wait()
        // Set before `ended` was left.
        return lock.withLock { result! }
    }

    // MARK: - Ending the group

    /// A child that has exited by itself is not ended by us: its result
    /// says how it ended, with no `endedBy`, and its monitor ends what it
    /// left in its group.
    private func end(because reason: SubprocessEnd) {
        lock.lock()
        guard endedBy == nil, result == nil, !reaped, !hasExited() else {
            lock.unlock()
            return
        }
        endedBy = reason
        lock.unlock()
        signalGroup(SIGTERM)
        closeInput()
        DispatchQueue.global().asyncAfter(deadline: .now() + request.gracePeriod.dispatchInterval) {
            [weak self] in self?.signalGroup(SIGKILL)
        }
    }

    /// Called under the lock, before the child is reaped. The monitor sets
    /// `exited` a moment after the exit, so the system is asked too,
    /// without waiting and without reaping.
    private func hasExited() -> Bool {
        if exited { return true }
        var info = siginfo_t()
        // With no exit yet it succeeds and leaves, or makes, the signal 0.
        guard waitid(P_PID, id_t(processID), &info, WEXITED | WNOWAIT | WNOHANG) == 0 else { return false }
        return info.si_signo == SIGCHLD
    }

    /// Signals the child's group, but never after the child is reaped: until
    /// then its process id, which is the group's id, cannot be reused.
    private func signalGroup(_ signal: Int32) {
        lock.lock()
        defer { lock.unlock() }
        if !reaped { _ = killpg(processID, signal) }
    }

    private func monitorUntilReaped() {
        // Wait for the child to exit without reaping it.
        var info = siginfo_t()
        while waitid(P_PID, id_t(processID), &info, WEXITED | WNOWAIT) != 0 && errno == EINTR {}
        lock.withLock { exited = true }
        closeInput()

        // End what it left running in its group: let the outputs drain a
        // moment, ask, give the grace period, then force.
        _ = PipeReader.waitForBoth(output, error, seconds: 0.25)
        signalGroup(SIGTERM)
        if !PipeReader.waitForBoth(output, error, seconds: request.gracePeriod.seconds) {
            signalGroup(SIGKILL)
            _ = PipeReader.waitForBoth(output, error, seconds: 2)
        } else {
            signalGroup(SIGKILL)
        }
        output.finish()
        error.finish()

        lock.lock()
        reaped = true
        lock.unlock()
        var status: Int32 = 0
        while waitpid(processID, &status, 0) < 0 && errno == EINTR {}

        let termination: SubprocessTermination = (status & 0x7f) == 0
            ? .exited((status >> 8) & 0xff)
            : .signaled(status & 0x7f)
        lock.lock()
        let finished = SubprocessResult(
            termination: termination,
            standardOutput: output.data,
            standardError: error.data,
            endedBy: endedBy,
            outputTruncated: output.truncated || error.truncated)
        result = finished
        let ready = waiters
        waiters = []
        lock.unlock()
        ended.leave()
        for waiter in ready { waiter.resume(returning: finished) }
    }
}

// MARK: - Writing session input

/// A local socket provides the child's standard input. It can interrupt a
/// blocked write on stop and suppress SIGPIPE per descriptor or per send.
private final class SessionInput: @unchecked Sendable {
    private let fd: Int32
    private let queue = DispatchQueue(label: "leverage.subprocess.input")
    private let lock = NSLock()
    private var closed = false

    init(fd: Int32) { self.fd = fd }

    /// The block holds `bytes` by reference and zeroes them itself before
    /// the caller resumes: zeroed by the caller instead, while the block
    /// still held them, a copy would be zeroed and the bytes written left.
    func write(_ bytes: SecretBytes) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                let written = Result { try self.writeAll(bytes.bytes) }
                bytes.zero()
                continuation.resume(with: written)
            }
        }
    }

    /// Writes on the caller's thread, in order with every queued write.
    func writeNow(_ bytes: Data) throws {
        try queue.sync { try writeAll(bytes) }
    }

    func finish() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            _ = shutdown(fd, Int32(SHUT_WR))
            // The queue still owns the descriptor while a write is in flight.
            // Releasing it here could hand the same number to an unrelated file.
            queue.async { [fd] in close(fd) }
        }
    }

    private func writeAll(_ bytes: Data) throws {
        guard !lock.withLock({ closed }) else { throw SubprocessInputError.closed }
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = send(fd, buffer.baseAddress?.advanced(by: offset), buffer.count - offset, flags)
                if count > 0 {
                    offset += count
                } else if count == 0 || errno != EINTR {
                    throw SubprocessInputError.writeFailed(errno: count == 0 ? EIO : errno)
                }
            }
        }
    }
}

// MARK: - Reading an output

/// Reads one pipe on a thread of its own until end of file.
private final class PipeReader: @unchecked Sendable {
    private let fd: Int32
    private let limit: Int
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var buffer = Data()
    private var dropped = false
    private var closed = false
    private var reachedEOF = false
    // Set once the reading thread has signalled end of file.
    private var finished = false
    // Set when `finish()` gave up waiting: the reading thread then drops
    // what it reads and closes the descriptor itself.
    private var abandoned = false
    // A session reads from the same capped buffer its result will return.
    private var lineStart = 0
    private var scanned = 0
    private var lineWaiters: [CheckedContinuation<Data?, Never>] = []

    init(fd: Int32, limit: Int) {
        self.fd = fd
        self.limit = limit
        let thread = Thread { [self] in readToEnd() }
        thread.name = "Subprocess output \(fd)"
        thread.start()
    }

    var data: Data { lock.withLock { buffer } }
    var truncated: Bool { lock.withLock { dropped } }

    func readLine() async -> Data? {
        await withCheckedContinuation { continuation in
            lock.withLock {
                lineWaiters.append(continuation)
                resumeLines()
            }
        }
    }

    // Called under the lock, scanning each byte at most once.
    private func resumeLines() {
        while !lineWaiters.isEmpty {
            if let newline = buffer[scanned...].firstIndex(of: 0x0A) {
                let line = Data(buffer[lineStart..<newline])
                lineStart = newline + 1
                scanned = lineStart
                lineWaiters.removeFirst().resume(returning: line)
                continue
            }
            scanned = buffer.endIndex
            guard reachedEOF || dropped || abandoned else { return }
            for waiter in lineWaiters { waiter.resume(returning: nil) }
            lineWaiters.removeAll()
        }
    }

    /// True when both readers reached end of file within `seconds`.
    static func waitForBoth(_ one: PipeReader, _ two: PipeReader, seconds: Double) -> Bool {
        let deadline = DispatchTime.now() + seconds
        return one.waitUntil(deadline) && two.waitUntil(deadline)
    }

    private func waitUntil(_ deadline: DispatchTime) -> Bool {
        if lock.withLock({ finished }) { return true }
        guard done.wait(timeout: deadline) == .success else { return false }
        lock.withLock { finished = true }
        return true
    }

    /// Stops reading: closes the read end once the reader is done, or
    /// leaves it to the reader, which then stops at its next read.
    func finish() {
        _ = waitUntil(.now() + 0.5)
        lock.withLock {
            if reachedEOF, !closed {
                closed = true
                close(fd)
            } else if !reachedEOF {
                // A writer still holds the pipe after SIGKILL (it left the
                // group). Closing the descriptor here would race the reading
                // thread, so the thread keeps it and closes it at end of file.
                abandoned = true
                resumeLines()
            }
        }
    }

    private func readToEnd() {
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                lock.withLock {
                    if abandoned { return }
                    let room = max(0, limit - buffer.count)
                    if count > room { dropped = true }
                    buffer.append(contentsOf: chunk[0..<min(count, room)])
                    resumeLines()
                }
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        let closeHere = lock.withLock { () -> Bool in
            reachedEOF = true
            resumeLines()
            if abandoned, !closed {
                closed = true
                return true
            }
            return false
        }
        if closeHere { close(fd) }
        done.signal()
    }
}

// MARK: - Spawning

private func makePipe() throws -> (read: Int32, write: Int32) {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else { throw SubprocessError.startFailed(call: "pipe", errno: errno) }
    for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    return (fds[0], fds[1])
}

private func makeInputPair() throws -> (parent: Int32, child: Int32) {
    var fds: [Int32] = [-1, -1]
    #if canImport(Darwin)
    let type = SOCK_STREAM
    #else
    let type = Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue)
    #endif
    guard socketpair(AF_UNIX, type, 0, &fds) == 0 else {
        throw SubprocessError.startFailed(call: "socketpair", errno: errno)
    }
    #if canImport(Darwin)
    var enabled: Int32 = 1
    guard setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
        let code = errno
        for fd in fds { close(fd) }
        throw SubprocessError.startFailed(call: "setsockopt", errno: code)
    }
    for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    #endif
    return (fds[0], fds[1])
}

private func spawn(
    _ request: SubprocessRequest, stdin: Int32?, stdout: Int32, stderr: Int32
) throws -> pid_t {
    #if canImport(Darwin)
    let executable = request.executable
    let argv = [request.executable] + request.arguments
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    #else
    var actions = posix_spawn_file_actions_t()
    var attributes = posix_spawnattr_t()
    var executable = request.executable
    var argv = [request.executable] + request.arguments
    // Glibc's posix_spawn_file_actions_addchdir_np is not reliably visible
    // to Swift, so on Linux a POSIX shell changes folder and then becomes
    // the program (exec), keeping its process id and group.
    if let folder = request.workingDirectory {
        executable = "/bin/sh"
        argv = ["/bin/sh", "-c", "cd -- \"$0\" && exec \"$@\"", folder] + argv
    }
    #endif
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }

    if let stdin {
        let status = posix_spawn_file_actions_adddup2(&actions, stdin, 0)
        guard status == 0 else {
            throw SubprocessError.startFailed(call: "posix_spawn_file_actions_adddup2", errno: status)
        }
    } else {
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    }
    posix_spawn_file_actions_adddup2(&actions, stdout, 1)
    posix_spawn_file_actions_adddup2(&actions, stderr, 2)
    #if canImport(Darwin)
    if let folder = request.workingDirectory {
        posix_spawn_file_actions_addchdir_np(&actions, folder)
    }
    #else
    // Linux has no POSIX_SPAWN_CLOEXEC_DEFAULT. After the dup2 actions above,
    // the child closes every descriptor from 3 up (glibc 2.34 and later, by
    // close_range in the child), so it inherits only standard input, output
    // and error, as on macOS. It runs in the child against the table copied
    // at spawn, so a descriptor another thread opens at the same moment is
    // closed too. If the child cannot close them, posix_spawn fails.
    let closing = posix_spawn_file_actions_addclosefrom_np(&actions, 3)
    guard closing == 0 else {
        throw SubprocessError.startFailed(call: "posix_spawn_file_actions_addclosefrom_np", errno: closing)
    }
    #endif

    #if canImport(Darwin)
    // Detach any controlling terminal (/dev/tty) and place the child in a
    // session and process group of its own (pgid == pid == sid). Do not set
    // POSIX_SPAWN_SETPGROUP alongside POSIX_SPAWN_SETSID, which returns EPERM.
    let flags = Int32(POSIX_SPAWN_SETSID) | Int32(POSIX_SPAWN_SETSIGMASK)
        | Int32(POSIX_SPAWN_SETSIGDEF) | Int32(POSIX_SPAWN_CLOEXEC_DEFAULT)
    posix_spawnattr_setflags(&attributes, Int16(flags))
    #else
    let flags = Int32(POSIX_SPAWN_SETPGROUP) | Int32(POSIX_SPAWN_SETSIGMASK) | Int32(POSIX_SPAWN_SETSIGDEF)
    posix_spawnattr_setflags(&attributes, Int16(flags))
    posix_spawnattr_setpgroup(&attributes, 0)
    #endif
    var noSignals = sigset_t()
    sigemptyset(&noSignals)
    posix_spawnattr_setsigmask(&attributes, &noSignals)
    var defaults = sigset_t()
    sigemptyset(&defaults)
    for signal in [SIGPIPE, SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGCHLD, SIGALRM, SIGUSR1, SIGUSR2] {
        sigaddset(&defaults, signal)
    }
    posix_spawnattr_setsigdefault(&attributes, &defaults)

    let environment = request.environment.map { "\($0.key)=\($0.value)" }.sorted()
    var pid: pid_t = 0
    let status = withCStrings(argv) { argvPointer in
        withCStrings(environment) { envPointer in
            posix_spawn(&pid, executable, &actions, &attributes, argvPointer, envPointer)
        }
    }
    guard status == 0 else { throw SubprocessError.startFailed(call: "posix_spawn", errno: status) }
    return pid
}

private func withCStrings<Result>(
    _ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> Result
) -> Result {
    var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    pointers.append(nil)
    defer { for pointer in pointers { free(pointer) } }
    return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
}

extension Duration {
    fileprivate var seconds: Double {
        let (whole, fraction) = components
        return Double(whole) + Double(fraction) / 1e18
    }

    fileprivate var dispatchInterval: DispatchTimeInterval {
        .nanoseconds(Int(min(seconds * 1e9, Double(Int.max / 2))))
    }
}
