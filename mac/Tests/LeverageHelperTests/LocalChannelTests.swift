import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

@Suite("Local helper channel", .timeLimit(.minutes(Patience.minutes(1))))
struct LocalChannelTests {
    @Test func tokenAndForgetSurviveFramingAndEOF() async throws {
        let rig = try HelperRig()
        let clock = Locked(ContinuousClock.now)
        let pending = PendingTokens(now: { clock.value }, sleep: { deadline in
            // Expire an absent take immediately without expiring a newly
            // delivered token during this test.
            if deadline - clock.value <= .seconds(5) { clock.value = deadline }
            else { try await Task.sleep(for: Patience.scaled(.seconds(60))) }
        })
        let vault = MemoryTokenVault()
        let log = CapturedLog()
        let runtime = HelperRuntime(
            api: rig.api, settings: rig.settings, timings: fastTimings, log: log.log,
            pending: pending, vault: vault)
        let kept = UUID()
        let forgotten = UUID()
        let token = "LVRG-TOKEN-000000000701"
        try vault.store(ProviderToken(provider: .openrouter, value: token), credentialID: forgotten)
        let pipe = Pipe()
        var bytes = try LocalHelperMessage.token(credentialID: kept, provider: .openrouter, token: token).encodeLine()
        bytes.append(Data("\nbroken with \(token)\n".utf8))
        bytes.append(try LocalHelperMessage.forget(credentialID: forgotten).encodeLine())
        bytes.append(0x0A)
        try pipe.fileHandleForWriting.write(contentsOf: bytes)
        try pipe.fileHandleForWriting.close()

        let loop = Task { await runtime.run() }
        defer { loop.cancel() }
        await LocalChannel(cleanup: runtime.cleanup, log: log.log).run(input: pipe.fileHandleForReading)

        // EOF ends the channel, while the helper can still take work.
        let request = helperRequest(.verify, credential: forgotten, params: .init(provider: .openrouter, credentialKind: .apiToken))
        let queue = RequestLoopTests.Queue([.success(request)])
        rig.api.script { $0.next = { _ in try await queue.next() } }
        #expect(await eventually { rig.calls(.reportRequestResult).count == 1 })
        await runtime.shutdown()
        #expect(await loop.value == HelperExitCode.stopped)

        // A second line cannot resurrect the token that was forgotten.
        let later = Pipe()
        var afterForget = try LocalHelperMessage.token(credentialID: forgotten, provider: .openrouter, token: token).encodeLine()
        afterForget.append(0x0A)
        try later.fileHandleForWriting.write(contentsOf: afterForget)
        try later.fileHandleForWriting.close()
        await LocalChannel(cleanup: runtime.cleanup, log: log.log).run(input: later.fileHandleForReading)

        let delivered = await pending.take(credentialID: kept) == ProviderToken(provider: .openrouter, value: token)
        let ignored = await pending.take(credentialID: forgotten) == nil
        #expect(ignored)
        #expect(delivered)
        let erased = try vault.read(credentialID: forgotten) == nil
        #expect(erased)
        #expect(log.text.components(separatedBy: "invalid local message").count == 2)
        let scrubbed = !log.text.contains(token) && !log.text.contains("broken with")
        #expect(scrubbed)
    }

    // MARK: The helper's token, the first line

    @Test("the helper's token is read from the first line only; the channel then reads the messages after it")
    func helperTokenFirstLine() async throws {
        let rig = try HelperRig()
        let log = CapturedLog()
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: log.log)
        let pipe = Pipe()
        var bytes = try LocalHelperMessage.helperToken(token: MadeUp.helperToken).encodeLine()
        bytes.append(0x0A)
        bytes.append(try LocalHelperMessage.hostedSession(token: "lvo_madeUpHostedSessionForTests").encodeLine())
        bytes.append(0x0A)
        // A second helper token later is ignored.
        bytes.append(try LocalHelperMessage.helperToken(token: "lvh_madeUpSecondTokenForTests").encodeLine())
        bytes.append(0x0A)
        try pipe.fileHandleForWriting.write(contentsOf: bytes)
        try pipe.fileHandleForWriting.close()

        let token = try LocalChannel.readHelperToken(from: pipe.fileHandleForReading.fileDescriptor)
        #expect(token == MadeUp.helperToken)
        await LocalChannel(cleanup: runtime.cleanup, hostedSession: runtime.hostedSession, log: log.log)
            .run(input: pipe.fileHandleForReading)

        #expect(log.text.contains("received the hosted session"))
        #expect(log.text.contains("ignored a helper token after the start"))
        #expect(!log.text.contains("invalid local message"))
        #expect(!log.text.contains("lvh_madeUp"))
    }

    @Test("a first line that is not the helper token message, or none in time, is refused without its bytes")
    func helperTokenRefused() throws {
        func refusal(_ text: String, keepOpen: Bool = false) throws -> LocalChannel.HelperTokenFailure? {
            let pipe = Pipe()
            try pipe.fileHandleForWriting.write(contentsOf: Data(text.utf8))
            if !keepOpen { try pipe.fileHandleForWriting.close() }
            defer { if keepOpen { try? pipe.fileHandleForWriting.close() } }
            do {
                _ = try LocalChannel.readHelperToken(
                    from: pipe.fileHandleForReading.fileDescriptor, timeout: .milliseconds(300))
                return nil
            } catch let failure as LocalChannel.HelperTokenFailure {
                return failure
            }
        }
        let forget = String(decoding: try LocalHelperMessage.forget(credentialID: UUID()).encodeLine(), as: UTF8.self)
        #expect(try refusal(forget + "\n") == .notHelperToken)
        #expect(try refusal(MadeUp.helperToken + "\n") == .notHelperToken)
        #expect(try refusal("") == .notRead(.empty))
        #expect(try refusal("", keepOpen: true) == .notRead(.timedOut))
        for failure in [LocalChannel.HelperTokenFailure.notHelperToken, .notRead(.tooLong)] {
            #expect(!failure.description.contains(MadeUp.helperToken))
        }
    }

    @Test("sign_in_code delivers codes to PendingSignInCodes without logging and zeroes bytes on consumption")
    func signInCodeDeliveryAndRedaction() async throws {
        let rig = try HelperRig()
        let pendingCodes = PendingSignInCodes()
        let log = CapturedLog()
        let runtime = HelperRuntime(
            api: rig.api, settings: rig.settings, timings: fastTimings, log: log.log,
            pendingSignInCodes: pendingCodes)
        let credentialID = UUID()
        let secretCode = "4/0AeanS0madeUpAuthorizationCodeForChannelTest"
        var dumped = ""
        dump(pendingCodes, to: &dumped)
        #expect(!dumped.contains(secretCode))

        let pipe = Pipe()
        var bytes = try LocalHelperMessage.signInCode(credentialID: credentialID, code: secretCode).encodeLine()
        bytes.append(Data("\nmalformed line with \(secretCode)\n".utf8))
        try pipe.fileHandleForWriting.write(contentsOf: bytes)
        try pipe.fileHandleForWriting.close()

        await LocalChannel(cleanup: runtime.cleanup, log: log.log).run(input: pipe.fileHandleForReading)

        let code = try #require(await pendingCodes.take(credentialID: credentialID, atMost: .seconds(5)))
        let consumed = code.takeData()
        #expect(String(decoding: consumed, as: UTF8.self) == secretCode)
        // Taking or zeroing wipes the stored bytes so a second take returns empty data.
        #expect(code.takeData().isEmpty)
        #expect(!String(describing: code).contains(secretCode))
        #expect(!log.text.contains(secretCode))
        #expect(log.text.contains("invalid local message"))
    }

    @Test("SignInCode rejects CRLF grapheme clusters, control bytes, Unicode line separators, and oversized codes")
    func signInCodeValidation() {
        let overLimit = String(repeating: "a", count: LocalHelperMessage.maxSignInCodeBytes + 1)
        for bad in ["", "abc\r\ndef", "\0", "\u{001B}", "\u{007F}", "\u{0085}", "\u{2028}", "\u{2029}", overLimit] {
            #expect(SignInCode(bad) == nil, "\(bad.debugDescription)")
        }
        let valid = SignInCode(String(repeating: "a", count: LocalHelperMessage.maxSignInCodeBytes))
        #expect(valid != nil)
        valid?.zero()
    }
}
