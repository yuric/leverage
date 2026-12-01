import Foundation
import LeverageKit

/// The runner's provider HTTP executor (ADR 0022, PRD FR-079): LeverageKit's
/// `ProviderHTTP`, built from the runner's own program and environment, so
/// that a runner inside the app bundle refuses the loopback override as the
/// helper does. The one request it sends today is a token run's sign-in
/// probe, the provider's validity request (`ProviderSecret.signInAnswer`,
/// ADR 0024 item 13). A run on Leverage's own loop would build its executor
/// here too (migration step 12b); today a `leverage_loop` harness is refused
/// before that (`RuntimeSettings`).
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
