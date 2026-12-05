import Foundation
import LeverageKit

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A provider's API token, held in the runner's memory only (FR-069). The
/// helper writes it once, as one line, to the runner's standard input, and
/// the runner reads it once at start (ADR 0024 item 8). It is not Codable,
/// and its description, debug description and mirror name no value, so no
/// log line, `dump` or interpolation can print it. Only `keyEnvironment` of
/// `ToolSettings` hands the value on, into a harness's own environment.
struct ProviderSecret: Sendable, Equatable, HidesToken {
    /// The longest token read, in bytes, without its line feed.
    static let maximumBytes = 8 << 10
    /// How long the runner waits for the line at start.
    static let readTimeout: Duration = .seconds(5)

    private let value: String

    init(_ value: String) { self.value = value }

    var fieldsWithoutToken: [(String, String)] { [("value", "[removed]")] }

    /// The value, for the one place that passes it on: a harness's key
    /// variable (`ToolSettings.keyEnvironment`).
    fileprivate var revealed: String { value }

    /// `text` with every copy of the token replaced by `mark`: a run's
    /// transcript never holds it (FR-200). The value itself stays here.
    func redacting(_ text: String, with mark: String) -> String {
        value.isEmpty ? text : text.replacingOccurrences(of: value, with: mark)
    }

    /// Why no token was read. None names a byte of what was read.
    enum ReadFailure: Error, Equatable, CustomStringConvertible {
        /// End of input before a whole line, or an empty line.
        case empty
        /// More than `maximumBytes` before the line feed.
        case tooLong
        /// No line feed within `readTimeout`.
        case timedOut
        /// The line is not UTF-8 text, or holds a control character.
        case notText
        /// Reading failed, with its errno.
        case readFailed(Int32)

        var description: String {
            switch self {
            case .empty: "no API token line arrived on standard input"
            case .tooLong: "the API token on standard input is longer than \(ProviderSecret.maximumBytes) bytes"
            case .timedOut: "no API token arrived on standard input within \(ProviderSecret.readTimeout)"
            case .notText: "the API token on standard input is not one line of text"
            case .readFailed(let code): "reading the API token from standard input failed: errno \(code)"
            }
        }
    }

    /// Reads one line from `fd`: at most `limit` bytes before its line feed,
    /// within `timeout`. Nothing after the line feed is read.
    static func readLine(
        from fd: Int32, limit: Int = maximumBytes, timeout: Duration = readTimeout
    ) throws -> ProviderSecret {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        defer { for index in bytes.indices { bytes[index] = 0 } }
        var byte: UInt8 = 0
        while true {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw ReadFailure.timedOut }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32(clamping: max(1, left.components.seconds * 1000
                + left.components.attoseconds / 1_000_000_000_000_000))
            let ready = poll(&poller, 1, milliseconds)
            if ready < 0 {
                if errno == EINTR { continue }
                throw ReadFailure.readFailed(errno)
            }
            if ready == 0 { throw ReadFailure.timedOut }
            // One byte at a time, so nothing past the line is taken.
            let count = read(fd, &byte, 1)
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw ReadFailure.readFailed(errno)
            }
            if count == 0 { throw ReadFailure.empty }
            if byte == 0x0A { break }
            guard bytes.count < limit else { throw ReadFailure.tooLong }
            bytes.append(byte)
        }
        byte = 0
        guard !bytes.isEmpty else { throw ReadFailure.empty }
        guard !bytes.contains(where: { $0 < 0x20 || $0 == 0x7F }),
              let text = String(bytes: bytes, encoding: .utf8)
        else { throw ReadFailure.notText }
        return ProviderSecret(text)
    }
}

extension ProviderSecret {
    /// Whether the token still works, for a run's sign-in probe after a
    /// failure its reply did not settle (ADR 0024 item 13): the provider's
    /// validity request through the runner's `ProviderHTTP` (FR-079), judged
    /// by `TokenValidity`. A refused token is signed out; a reply that
    /// settles nothing, or no reply, says nothing either way. Only the
    /// verdict is logged.
    func signInAnswer(
        provider: Provider, timeLimit: Duration, environment: [String: String], log: Log
    ) async -> SignInAnswer {
        do {
            let http = try RunnerHTTP.executor(environment: environment)
            let reply = try await http.get(provider, token: revealed, timeout: timeLimit)
            let verdict = TokenValidity.verdict(of: reply, provider: provider)
            log.info("the token's validity request says \(verdict.rawValue)")
            switch verdict {
            case .works: return .signedIn
            case .rejected: return .signedOut
            case .noAnswer: return .couldNotTell
            }
        } catch {
            log.info("the token's validity request was not answered")
            return .couldNotTell
        }
    }
}

extension ToolSettings {
    /// The harness's key variable holding the run's API token, for the
    /// tool's own environment and nothing else (FR-069). Empty for a run
    /// with no token. The harness's translation adds it only when its
    /// descriptor names a key variable.
    func keyEnvironment(variable: String) -> [String: String] {
        guard let providerToken else { return [:] }
        return [variable: providerToken.revealed]
    }
}
