import Foundation
import LeverageKit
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

    @Test("the runner's own program is the one it checks")
    func ownProgram() {
        #expect(RunnerHTTP.ownExecutable.isFileURL)
        #expect(!RunnerHTTP.ownExecutable.path.isEmpty)
    }
}
