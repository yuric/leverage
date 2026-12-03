import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

/// The runner's provider HTTP executor applies the bundle check to the
/// runner's own program (ADR 0022 step 10, FR-079): a runner inside the app
/// bundle refuses the loopback override, as the helper does.
@Suite("Runner HTTP")
struct RunnerHTTPTests {
    private static let override = [EnvironmentKeys.providerAPIBase: "http://127.0.0.1:48152"]
    private static let bundled = URL(fileURLWithPath: "/Applications/Leverage.app/Contents/MacOS/LeverageRunner")
    private static let development = URL(fileURLWithPath: "/tmp/build/debug/LeverageRunner")

    @Test("a bundled runner refuses the loopback override")
    func bundledRefusesOverride() {
        #expect(throws: ProviderHTTP.Failure(host: "", code: .invalidOverride)) {
            _ = try RunnerHTTP.executor(environment: Self.override, executableURL: Self.bundled)
        }
    }

    @Test("a development runner outside a bundle takes the loopback override")
    func developmentTakesOverride() throws {
        _ = try RunnerHTTP.executor(environment: Self.override, executableURL: Self.development)
    }

    @Test("a bundled runner with no override has an executor")
    func bundledWithoutOverride() throws {
        _ = try RunnerHTTP.executor(environment: [:], executableURL: Self.bundled)
    }

    /// FR-074: the environment the helper builds for the runner carries the
    /// loopback address, so the token sign-in probe after a failure no rule
    /// settles reaches the stand-in, not the provider's catalog URL.
    @Test("a token's sign-in probe with the loopback override reaches the loopback server at the provider's path")
    func signInProbeReachesLoopback() async throws {
        let server = try Subprocess.startSession(SubprocessRequest(
            executable: "/usr/bin/env", arguments: ["python3", "-c", Self.refusingServer],
            environment: [EnvironmentKeys.path: "/usr/bin:/bin"],
            timeLimit: Patience.scaled(.seconds(30)), gracePeriod: .seconds(1)))
        defer { server.stop() }
        let line = try #require(await server.readLine())
        let port = try #require(Int(String(decoding: line, as: UTF8.self)))
        let token = ProviderSecret("made-up-LVRG-TOKEN-0a1b2c3d4e5f")
        let answer = await token.signInAnswer(
            provider: .claudeApi, timeLimit: Patience.scaled(.seconds(30)),
            environment: [EnvironmentKeys.providerAPIBase: "http://127.0.0.1:\(port)"],
            log: Log(component: "test", write: { _ in }))
        #expect(answer == .signedOut)
        server.stop()
        let result = await server.wait()
        let paths = String(decoding: result.standardOutput, as: UTF8.self).split(separator: "\n").dropFirst()
        #expect(Array(paths) == ["/v1/models"])
    }

    /// Answers every GET with 401, the provider's refusal of the token.
    private static let refusingServer = """
        import os
        from http.server import BaseHTTPRequestHandler, HTTPServer

        class Refuse(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                print(self.path, flush=True)
                self.send_response(401)
                self.send_header('Content-Length', '0')
                self.end_headers()

        parent = os.getppid()
        with HTTPServer(('127.0.0.1', 0), Refuse) as server:
            server.timeout = 0.25
            print(server.server_port, flush=True)
            while parent != 1 and os.getppid() == parent:
                server.handle_request()
        """

    @Test("the runner's own program is the one it checks")
    func ownProgram() {
        #expect(RunnerHTTP.ownExecutable.isFileURL)
        #expect(!RunnerHTTP.ownExecutable.path.isEmpty)
    }
}
