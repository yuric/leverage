import Foundation
import LeverageKit

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One JSON object per LF-terminated line on the helper's standard input.
/// The first line is the helper's token (`readHelperToken`), read before
/// the channel runs; the lines after it are the app's messages.
struct LocalChannel: Sendable {
    let cleanup: CredentialCleanup
    /// Where the hosted session the app sends is kept (FR-188).
    let hostedSession: PipedHostedSession
    let log: Log

    init(cleanup: CredentialCleanup, hostedSession: PipedHostedSession = PipedHostedSession(), log: Log) {
        self.cleanup = cleanup
        self.hostedSession = hostedSession
        self.log = log
    }

    private static let lineLimit = 64 * 1024

    /// Why the helper did not get its token at start. None holds a byte
    /// of what was read.
    enum HelperTokenFailure: Error, Equatable, CustomStringConvertible {
        case notRead(StandardInputLine.Failure)
        /// The first line is not a helper token message.
        case notHelperToken

        var description: String {
            switch self {
            case .notRead(let failure):
                failure.description(naming: "helper token", limit: LocalChannel.helperTokenLimit,
                                    timeout: LocalChannel.helperTokenTimeout)
            case .notHelperToken: "the first line on standard input is not the helper token message"
            }
        }
    }

    /// The app writes no longer first line (`Subprocess.firstLineLimit`).
    static let helperTokenLimit = Subprocess.firstLineLimit
    static let helperTokenTimeout: Duration = .seconds(10)

    /// The helper's token: the first line of `fd`, which must be the
    /// app's `helper_token` message. Only that line is read; the channel
    /// reads the rest.
    static func readHelperToken(from fd: Int32, timeout: Duration = helperTokenTimeout) throws -> String {
        let line: String
        do {
            line = try StandardInputLine.read(from: fd, limit: helperTokenLimit, timeout: timeout)
        } catch let failure as StandardInputLine.Failure {
            throw HelperTokenFailure.notRead(failure)
        }
        guard case .helperToken(let token)? = try? LocalHelperMessage.decodeLine(Data(line.utf8)) else {
            throw HelperTokenFailure.notHelperToken
        }
        return token
    }

    /// EOF closes this channel. The helper's other work is independent.
    func run(input: FileHandle) async {
        let fd = fcntl(input.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard fd >= 0 else {
            log.warning("could not open the local channel")
            return
        }
        let (chunks, continuation) = AsyncStream<Data>.makeStream()
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        source.setCancelHandler { _ = close(fd) }
        source.setEventHandler {
            var bytes = [UInt8](repeating: 0, count: 4096)
            let count = read(fd, &bytes, bytes.count)
            if count > 0 {
                continuation.yield(Data(bytes.prefix(count)))
            } else if count == 0 || errno != EINTR {
                continuation.finish()
                source.cancel()
            }
        }
        source.resume()
        defer { source.cancel() }

        var line = Data()
        var oversized = false
        for await chunk in chunks {
            if Task.isCancelled { return }
            for byte in chunk {
                if byte == 0x0A {
                    if oversized {
                        log.warning("invalid local message")
                    } else {
                        await receive(line)
                    }
                    line.removeAll(keepingCapacity: true)
                    oversized = false
                } else if !oversized {
                    if line.count == Self.lineLimit {
                        line.removeAll(keepingCapacity: true)
                        oversized = true
                    } else {
                        line.append(byte)
                    }
                }
            }
        }
        if !Task.isCancelled && (oversized || !line.isEmpty) {
            log.warning("invalid local message")
        }
    }

    private func receive(_ line: Data) async {
        guard let message = try? LocalHelperMessage.decodeLine(line) else {
            log.warning("invalid local message")
            return
        }
        switch message {
        case .token(let id, let provider, let token):
            await cleanup.acceptToken(ProviderToken(provider: provider, value: token), credentialID: id)
        case .forget(let id):
            await cleanup.forget(id)
        case .cancelRequest(let requestID):
            await cleanup.cancelRequest(requestID)
        case .signInCode(let id, let code):
            await cleanup.acceptSignInCode(code, credentialID: id)
        case .hostedSession(let token):
            hostedSession.set(token)
            log.info("received the hosted session")
        case .helperToken:
            // Read once, at start; a later one changes nothing.
            log.warning("ignored a helper token after the start")
        }
    }
}
