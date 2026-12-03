import Foundation
import LeverageKit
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

    @Test("the no-argument executor is refused before any connection")
    func noArgument() async {
        await ProviderHTTPTestGuard.$throwsInsteadOfStopping.withValue(true) {
            await #expect(throws: ProviderHTTPTestGuard.Violation(host: "api.openai.com")) {
                _ = try await ProviderHTTP().get(.openaiApi, token: Self.token, timeout: .seconds(30))
            }
        }
    }

    @Test("the parameterized executor with an empty environment and no stand-in is refused", arguments: [
        Provider.claudeApi, .openaiApi, .geminiApi, .grokApi, .openrouter,
    ])
    func emptyEnvironment(_ provider: Provider) async throws {
        let http = try ProviderHTTP(executableURL: Self.executable, environment: [:])
        let started = ContinuousClock.now
        await ProviderHTTPTestGuard.$throwsInsteadOfStopping.withValue(true) {
            await #expect(throws: ProviderHTTPTestGuard.Violation.self) {
                _ = try await http.get(provider, token: Self.token, timeout: .seconds(30))
            }
        }
        // A real attempt would take a network round trip or fail as a
        // transport error; the refusal comes at once.
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test("an empty list of stand-ins does not count as routing")
    func emptyStandIns() async throws {
        let http = try ProviderHTTP(executableURL: Self.executable, environment: [:], protocolClasses: [])
        await ProviderHTTPTestGuard.$throwsInsteadOfStopping.withValue(true) {
            await #expect(throws: ProviderHTTPTestGuard.Violation.self) {
                _ = try await http.get(.openaiApi, token: Self.token, timeout: .seconds(30))
            }
        }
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

    @Test("a loopback override still reaches the loopback host")
    func loopbackOverride() async throws {
        GuardProtocol.reset()
        let http = try ProviderHTTP(
            executableURL: Self.executable, environment: [EnvironmentKeys.providerAPIBase: "http://127.0.0.1:48152"],
            protocolClasses: [GuardProtocol.self])
        #expect(try await http.get(.openaiApi, token: Self.token, timeout: .seconds(30)).status == 200)
        // Without a stand-in class the loopback origin is not a violation:
        // the request goes out and fails to connect (nothing listens).
        let bare = try ProviderHTTP(executableURL: Self.executable,
                                    environment: [EnvironmentKeys.providerAPIBase: "http://127.0.0.1:1"])
        await #expect(throws: ProviderHTTP.Failure.self) {
            _ = try await bare.get(.openaiApi, token: Self.token, timeout: .seconds(30))
        }
    }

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
