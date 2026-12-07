import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// FR-074 in the end-to-end tests: this test program is seen as a test
/// process on every toolchain, and the helper it starts, which is not one,
/// always gets a validated loopback provider address: the test's stand-in
/// provider API, or a listener the harness owns.
struct HelperProviderBaseTests {
    private static let helper = URL(fileURLWithPath: "/tmp/build/LeverageHelper")
    /// Built from pieces so no token-shaped literal sits in the source.
    private static let launcherToken = ["made", "up", "launch", "value"].joined(separator: "-")
    private static let marked = "made-up-LVRG-TOKEN-0a1b2c3d4e5f"

    /// On Linux, Swift 6.4 runs these tests from `<Target>-test-runner`
    /// beside `<Target>.so`, with no .xctest bundle and no Objective-C
    /// XCTestCase; older toolchains from a program named .xctest.
    @Test("the provider HTTP guard sees this end-to-end test program as a test process")
    func guardIsOn() {
        #expect(ProviderHTTPTestGuard.inTestProcess)
        #if os(Linux)
        let program = Bundle.main.executableURL?.lastPathComponent ?? ""
        #expect(program.hasSuffix("-test-runner") || program.hasSuffix(".xctest"), "\(program)")
        #endif
    }

    @Test("a helper started with no provider address is given the harness's own loopback listener")
    func omittedOverride() async throws {
        let folder = try TestFolder("provider-base")
        // The harness's own initializer, with the address left out. Like
        // the real helper, the child reads its token line first, and echoes
        // it to standard error; it then runs `env`, which prints the
        // environment it was given. A child that never read the line could
        // exit before the launch wrote it, which fails the launch.
        let child = try folder.folder("bin").appendingPathComponent("reads-token-then-env")
        try Data("#!/bin/sh\nIFS= read -r line || exit 9\nprintf '%s\\n' \"$line\" >&2\nexec /usr/bin/env\n".utf8)
            .write(to: child)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.path)
        let helper = try await RunningHelper(
            token: Self.launcherToken, folder: folder, tools: nil, executable: child.path)
        let sink = try #require(helper.providerSink)
        let result = await helper.process.wait()
        #expect(result.termination == .exited(0))
        var readToken: String?
        let firstLine = result.standardError.split(separator: 0x0A).first.map { Data($0) }
        if case .helperToken(let token)? = firstLine.flatMap({ try? LocalHelperMessage.decodeLine($0) }) {
            readToken = token
        }
        #expect(readToken == Self.launcherToken)
        let printed = String(decoding: result.standardOutput, as: UTF8.self)
        let prefix = EnvironmentKeys.providerAPIBase + "="
        let received = printed.split(separator: "\n").filter { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
        #expect(received == [sink.endpoint.absoluteString])
        // The helper's token goes on its standard input, never its environment.
        #expect(!printed.contains(Self.launcherToken))
        #expect(!printed.contains(EnvironmentKeys.helperToken))
        #expect(sink.endpoint.host() == "127.0.0.1")
        #expect((sink.endpoint.port ?? 0) > 1)
        // The helper builds its executor from that address alone; a request
        // to it reaches the sink, which closes it without an answer.
        let given = try #require(received.first)
        let http = try ProviderHTTP(executableURL: Self.helper, environment: [EnvironmentKeys.providerAPIBase: given])
        await #expect(throws: ProviderHTTP.Failure.self) {
            _ = try await http.get(.openaiApi, token: Self.marked, timeout: Patience.scaled(.seconds(30)))
        }
        // URLSession may retry a GET whose connection was dropped.
        #expect(sink.connections >= 1)
        await helper.stop()
    }

    @Test("a named provider address is passed through")
    func namedOverride() throws {
        let folder = try TestFolder("provider-base-named")
        let named = URL(string: "http://127.0.0.1:49155")!
        let request = try RunningHelper.request(
            folder: folder, tools: nil, providerAPIBase: named,
            executable: "/usr/bin/env")
        #expect(request.environment[EnvironmentKeys.providerAPIBase] == named.absoluteString)
    }
}
