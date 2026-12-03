import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

/// FR-074 at the subprocess boundary: the helper the end-to-end tests start
/// is not a test process, so its launcher always hands it a validated
/// loopback provider address, even when a test names none.
struct HelperProviderBaseTests {
    private static let helper = URL(fileURLWithPath: "/tmp/build/LeverageHelper")
    /// Built from pieces so no token-shaped literal sits in the source.
    private static let launcherToken = ["made", "up", "launch", "value"].joined(separator: "-")

    @Test("an omitted provider address becomes a loopback address the executor accepts", arguments: [true, false])
    func omittedOverride(withStandIns: Bool) async throws {
        let folder = try TestFolder("provider-base")
        let tools = withStandIns ? try StandIns.copy(into: folder.folder("tools")) : nil
        let request = try RunningHelper.request(
            token: Self.launcherToken, folder: folder, tools: tools, executable: "/usr/bin/env")
        let result = try await Subprocess.run(request)
        let printed = String(decoding: result.standardOutput, as: UTF8.self)
            .split(separator: "\n").first { $0.hasPrefix("\(EnvironmentKeys.providerAPIBase)=") }
        let base = try #require(printed).dropFirst(EnvironmentKeys.providerAPIBase.count + 1)
        #expect(base == "http://127.0.0.1:1")
        // The helper builds its executor from this environment alone.
        _ = try ProviderHTTP(executableURL: Self.helper, environment: [EnvironmentKeys.providerAPIBase: String(base)])
    }

    @Test("a named provider address is passed through")
    func namedOverride() throws {
        let folder = try TestFolder("provider-base-named")
        let named = URL(string: "http://127.0.0.1:49155")!
        let request = try RunningHelper.request(
            token: Self.launcherToken, folder: folder, tools: nil, providerAPIBase: named,
            executable: "/usr/bin/env")
        #expect(request.environment[EnvironmentKeys.providerAPIBase] == named.absoluteString)
    }
}
