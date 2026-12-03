import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// FR-074 at run time: a test that builds `ProviderHTTP` without stand-in
/// routing is refused before any connection, not left to reach a real host.
@Suite("Provider HTTP test guard", .serialized)
struct ProviderHTTPTestGuardTests {
    private static let token = "pretend-LVRG-TOKEN-a1b2c3d4e5f6-unit-test"
    private static let executable = URL(fileURLWithPath: "/tmp/build/LeverageHelper")

    @Test("this process is seen as a test process")
    func detectsTests() {
        #expect(ProviderHTTPTestGuard.inTestProcess)
    }

    /// Runs `body` with the guard throwing and every send trapped, and
    /// returns the addresses that reached the send. A regression of the
    /// guard then fails the test without any connection.
    private func refused(
        _ http: ProviderHTTP, _ provider: Provider = .openaiApi
    ) async -> (violation: Bool, sends: [URL]) {
        let sends = Locked<[URL]>([])
        var violation = false
        await ProviderHTTPTestGuard.$throwsInsteadOfStopping.withValue(true) {
            await ProviderHTTPTestGuard.$sendTrap.withValue({ url in sends.update { $0.append(url) } }) {
                do {
                    _ = try await http.get(provider, token: Self.token, timeout: .seconds(30))
                } catch is ProviderHTTPTestGuard.Violation {
                    violation = true
                } catch {}
            }
        }
        return (violation, sends.value)
    }

    @Test("the no-argument executor is refused before any send")
    func noArgument() async {
        let outcome = await refused(ProviderHTTP())
        #expect(outcome.violation)
        #expect(outcome.sends.isEmpty)
    }

    @Test("the parameterized executor with an empty environment and no stand-in is refused", arguments: [
        Provider.claudeApi, .openaiApi, .geminiApi, .grokApi, .openrouter,
    ])
    func emptyEnvironment(_ provider: Provider) async throws {
        let http = try ProviderHTTP(executableURL: Self.executable, environment: [:])
        let outcome = await refused(http, provider)
        #expect(outcome.violation)
        #expect(outcome.sends.isEmpty)
    }

    @Test("an empty list of stand-ins does not count as routing")
    func emptyStandIns() async throws {
        let http = try ProviderHTTP(executableURL: Self.executable, environment: [:], protocolClasses: [])
        let outcome = await refused(http)
        #expect(outcome.violation)
        #expect(outcome.sends.isEmpty)
    }

    @Test("a list that carries Foundation's own handlers does not count as routing")
    func systemClasses() async throws {
        let system = try #require(URLSessionConfiguration.ephemeral.protocolClasses)
        #expect(!system.isEmpty)
        let http = try ProviderHTTP(executableURL: Self.executable, environment: [:],
                                    protocolClasses: system + [GuardProtocol.self])
        let outcome = await refused(http)
        #expect(outcome.violation)
        #expect(outcome.sends.isEmpty)
        #expect(!ProviderHTTPTestGuard.answersInMemoryOnly(system))
        #expect(!ProviderHTTPTestGuard.answersInMemoryOnly([URLProtocol.self]))
        #expect(!ProviderHTTPTestGuard.answersInMemoryOnly(nil))
        #expect(ProviderHTTPTestGuard.answersInMemoryOnly([GuardProtocol.self]))
    }

    @Test("a URLProtocol stand-in still answers a provider address")
    func standIn() async throws {
        GuardProtocol.reset()
        let http = try ProviderHTTP(executableURL: Self.executable, environment: [:],
                                    protocolClasses: [GuardProtocol.self])
        let reply = try await http.get(.openaiApi, token: Self.token, timeout: .seconds(30))
        #expect(reply.status == 200)
        #expect(GuardProtocol.count == 1)
    }

    @Test("a loopback override still reaches the loopback server, at the provider's path")
    func loopbackOverride() async throws {
        let server = try Subprocess.startSession(SubprocessRequest(
            executable: "/usr/bin/env", arguments: ["python3", "-c", Self.loopbackServer],
            environment: [EnvironmentKeys.path: "/usr/bin:/bin"],
            timeLimit: Patience.scaled(.seconds(30)), gracePeriod: .seconds(1)))
        defer { server.stop() }
        let line = try #require(await server.readLine())
        let port = try #require(Int(String(decoding: line, as: UTF8.self)))
        let http = try ProviderHTTP(
            executableURL: Self.executable,
            environment: [EnvironmentKeys.providerAPIBase: "http://127.0.0.1:\(port)"])
        let reply = try await http.get(.openaiApi, token: Self.token, timeout: Patience.scaled(.seconds(30)))
        #expect(reply.status == 200)
        server.stop()
        let result = await server.wait()
        let paths = String(decoding: result.standardOutput, as: UTF8.self).split(separator: "\n").dropFirst()
        #expect(Array(paths) == ["/v1/models"])
    }

    private static let loopbackServer = """
        import os
        from http.server import BaseHTTPRequestHandler, HTTPServer

        class Reply(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                print(self.path, flush=True)
                self.send_response(200)
                self.send_header('Content-Length', '0')
                self.end_headers()

        parent = os.getppid()
        with HTTPServer(('127.0.0.1', 0), Reply) as server:
            server.timeout = 0.25
            print(server.server_port, flush=True)
            while parent != 1 and os.getppid() == parent:
                server.handle_request()
        """

    @Test("outside a test process nothing is refused")
    func productionUnchanged() throws {
        try ProviderHTTPTestGuard.check(
            host: "api.openai.com", viaLoopbackOverride: false, viaStandIn: false, inTestProcess: false)
        #expect(throws: ProviderHTTPTestGuard.Violation.self) {
            try ProviderHTTPTestGuard.$throwsInsteadOfStopping.withValue(true) {
                try ProviderHTTPTestGuard.check(
                    host: "api.openai.com", viaLoopbackOverride: false, viaStandIn: false, inTestProcess: true)
            }
        }
    }

    @Test("a shipped program is not taken for a test runner")
    func shippedProgram() {
        #expect(!ProviderHTTPTestGuard.isTestProcess(
            bundlePaths: ["/Applications/Leverage.app", "/System/Library/Frameworks/Foundation.framework"],
            arguments: ["/Applications/Leverage.app/Contents/MacOS/LeverageHelper"], xctestLoaded: false))
        #expect(ProviderHTTPTestGuard.isTestProcess(
            bundlePaths: ["/x/LeveragePackageTests.xctest"], arguments: ["/usr/bin/x"], xctestLoaded: false))
        #expect(ProviderHTTPTestGuard.isTestProcess(
            bundlePaths: [], arguments: ["/usr/bin/xctest"], xctestLoaded: false))
        #expect(ProviderHTTPTestGuard.isTestProcess(
            bundlePaths: [], arguments: ["/x/LeveragePackageTests.xctest"], xctestLoaded: false))
    }
}

private final class GuardProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen = 0
    static var count: Int { lock.withLock { seen } }
    static func reset() { lock.withLock { seen = 0 } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.withLock { Self.seen += 1 }
        let reply = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
