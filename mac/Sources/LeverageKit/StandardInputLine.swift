import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One secret line read from a child's standard input at its start. A
/// parent hands a token to the program it starts this way, never in its
/// environment: any process of the same user can read another's startup
/// environment. The helper gets its own token so from the app, and the
/// runner its seat token and a run's API token so from the helper.
public enum StandardInputLine {
    /// Why no line was read. None names a byte of what was read.
    public enum Failure: Error, Equatable, Sendable, CustomStringConvertible {
        /// End of input before a whole line, or an empty line.
        case empty
        /// More than the limit before the line feed.
        case tooLong
        /// No line feed within the time allowed.
        case timedOut
        /// The line is not UTF-8 text, or holds a control character.
        case notText
        /// Reading failed, with its errno.
        case readFailed(Int32)

        /// Says what was not read: `what` names it, such as "seat token".
        public func description(naming what: String, limit: Int, timeout: Duration) -> String {
            switch self {
            case .empty: "no \(what) line arrived on standard input"
            case .tooLong: "the \(what) on standard input is longer than \(limit) bytes"
            case .timedOut: "no \(what) arrived on standard input within \(timeout)"
            case .notText: "the \(what) on standard input is not one line of text"
            case .readFailed(let code): "reading the \(what) from standard input failed: errno \(code)"
            }
        }

        public var description: String {
            switch self {
            case .empty: "no line arrived on standard input"
            case .tooLong: "the line on standard input is too long"
            case .timedOut: "no line arrived on standard input in time"
            case .notText: "the line on standard input is not one line of text"
            case .readFailed(let code): "reading standard input failed: errno \(code)"
            }
        }
    }

    /// `value` and its line feed, for a parent to write: refused when it is
    /// empty or holds any byte below 0x20 or 0x7F, so a token can never end
    /// early or add a line the child would read as the next one.
    public static func framed(_ value: String) throws -> Data {
        var line = Data(value.utf8)
        guard !line.isEmpty else { throw Failure.empty }
        guard !line.contains(where: { $0 < 0x20 || $0 == 0x7F }) else {
            line.resetBytes(in: 0..<line.count)
            throw Failure.notText
        }
        line.append(0x0A)
        return line
    }

    /// Reads one line from `fd`: at most `limit` bytes before its line feed,
    /// within `timeout`. Nothing after the line feed is read, so what follows
    /// stays for the next reader. The bytes read are zeroed before return.
    public static func read(from fd: Int32, limit: Int, timeout: Duration) throws -> String {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        defer { for index in bytes.indices { bytes[index] = 0 } }
        var byte: UInt8 = 0
        while true {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw Failure.timedOut }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32(clamping: max(1, left.components.seconds * 1000
                + left.components.attoseconds / 1_000_000_000_000_000))
            let ready = poll(&poller, 1, milliseconds)
            if ready < 0 {
                if errno == EINTR { continue }
                throw Failure.readFailed(errno)
            }
            if ready == 0 { throw Failure.timedOut }
            // One byte at a time, so nothing past the line is taken.
            #if canImport(Darwin)
            let count = Darwin.read(fd, &byte, 1)
            #else
            let count = Glibc.read(fd, &byte, 1)
            #endif
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw Failure.readFailed(errno)
            }
            if count == 0 { throw Failure.empty }
            if byte == 0x0A { break }
            guard bytes.count < limit else { throw Failure.tooLong }
            bytes.append(byte)
        }
        byte = 0
        guard !bytes.isEmpty else { throw Failure.empty }
        guard !bytes.contains(where: { $0 < 0x20 || $0 == 0x7F }),
              let text = String(bytes: bytes, encoding: .utf8)
        else { throw Failure.notText }
        return text
    }
}
