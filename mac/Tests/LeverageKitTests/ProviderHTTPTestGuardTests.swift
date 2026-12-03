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

    /// A test gives no URLProtocol of its own, which could send the request
    /// onward: it gives a `StandIn`, which LeverageKit's own handler asks.
    @Test("a stand-in answers a provider address in memory and sees the request as sent")
    func standIn() async throws {
        let seen = Locked<[URLRequest]>([])
        let standIn = ProviderHTTP.StandIn { request in
            seen.update { $0.append(request) }
            return .reply(status: 200, body: Data("{}".utf8))
        }
        let http = try ProviderHTTP(executableURL: Self.executable, environment: [:], standIn: standIn)
        let reply = try await http.get(.openaiApi, token: Self.token, timeout: .seconds(30))
        #expect(reply.status == 200)
        #expect(reply.body == Data("{}".utf8))
        let request = try #require(seen.value.count == 1 ? seen.value.first : nil)
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/models")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.token)")
        // The route to the stand-in stays inside LeverageKit's handler.
        let headers = (request.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() }
        #expect(!headers.contains { $0.contains("stand-in") })
    }

    @Test("each executor reaches its own stand-in, also when requests overlap")
    func standInsApart() async throws {
        func executor(_ status: Int) throws -> ProviderHTTP {
            try ProviderHTTP(executableURL: Self.executable, environment: [:],
                             standIn: ProviderHTTP.StandIn { _ in .reply(status: status) })
        }
        let first = try executor(201)
        let second = try executor(202)
        async let one = first.get(.openaiApi, token: Self.token, timeout: .seconds(30))
        async let two = second.get(.openaiApi, token: Self.token, timeout: .seconds(30))
        let statuses = try await [one.status, two.status]
        #expect(statuses == [201, 202])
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

    @Test("a shipped program is not taken for a test runner, and each test runner layout is")
    func shippedProgram() {
        let nothing: (String) -> Bool = { _ in false }
        for program in ["LeverageApp", "LeverageHelper", "LeverageRunner", "LeverageMCP"] {
            #expect(!ProviderHTTPTestGuard.isTestProcess(
                bundlePaths: ["/Applications/Leverage.app", "/System/Library/Frameworks/Foundation.framework"],
                program: "/Applications/Leverage.app/Contents/MacOS/\(program)", xctestLoaded: false,
                fileExists: { _ in true }))
            #expect(!ProviderHTTPTestGuard.isTestProcess(
                bundlePaths: [], program: "/b/.build/debug/\(program)", xctestLoaded: false, fileExists: { _ in true }))
        }
        #expect(ProviderHTTPTestGuard.isTestProcess(
            bundlePaths: ["/x/LeveragePackageTests.xctest"], program: "/usr/bin/x", xctestLoaded: false,
            fileExists: nothing))
        #expect(ProviderHTTPTestGuard.isTestProcess(
            bundlePaths: [], program: "/usr/bin/xctest", xctestLoaded: false, fileExists: nothing))
        #expect(ProviderHTTPTestGuard.isTestProcess(
            bundlePaths: [], program: "/x/LeveragePackageTests.xctest", xctestLoaded: false, fileExists: nothing))
        #expect(ProviderHTTPTestGuard.isTestProcess(
            bundlePaths: [], program: "/x/swiftpm-testing-helper", xctestLoaded: false, fileExists: nothing))
    }

    /// Swift 6.4's SwiftPM on Linux: `<Target>-test-runner` beside
    /// `<Target>.so`, no .xctest bundle and no Objective-C XCTestCase.
    @Test("the Linux test runner beside its shared library is a test runner; the name alone is not")
    func linuxRunner() {
        let folder = "/b/.build/x86_64-unknown-linux-gnu/debug"
        let library = "\(folder)/LeverageEndToEndTests.so"
        #expect(ProviderHTTPTestGuard.isTestProcess(
            bundlePaths: [], program: "\(folder)/LeverageEndToEndTests-test-runner", xctestLoaded: false,
            fileExists: { $0 == library }))
        #expect(!ProviderHTTPTestGuard.isTestProcess(
            bundlePaths: [], program: "\(folder)/LeverageEndToEndTests-test-runner", xctestLoaded: false,
            fileExists: { _ in false }))
        #expect(!ProviderHTTPTestGuard.isTestProcess(
            bundlePaths: [], program: "\(folder)/-test-runner", xctestLoaded: false, fileExists: { _ in true }))
    }
}
