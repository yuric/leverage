import Foundation
import LeverageKit

/// The runner's provider HTTP executor (ADR 0022, PRD FR-079): LeverageKit's
/// `ProviderHTTP`, built from the runner's own program and environment, so
/// that a runner inside the app bundle refuses the loopback override as the
/// helper does. No run sends a provider request yet. The first that will is
/// a run on Leverage's own loop, which builds its executor here when its
/// configuration is read (migration step 12b); today a `leverage_loop`
/// harness is refused before that (`RuntimeSettings`).
enum RunnerHTTP {
    /// The runner's own program, as the helper finds its own.
    static var ownExecutable: URL {
        Bundle.main.executableURL
            ?? URL(fileURLWithPath: CommandLine.arguments.first ?? "LeverageRunner")
    }

    /// The executor, or `ProviderHTTP.Failure` `invalidOverride` when the
    /// environment holds an override this program may not take.
    static func executor(
        environment: [String: String], executableURL: URL = RunnerHTTP.ownExecutable
    ) throws -> ProviderHTTP {
        try ProviderHTTP(executableURL: executableURL, environment: environment)
    }
}
