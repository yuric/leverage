import Foundation
import LeverageKit

/// What the helper works with, without its token: where the API is, the
/// support folder, the runner program, the folder of stand-in tools when a
/// test sets one, and the helper's own environment, which every child's
/// allow-listed environment is built from (CL-10).
struct HelperSettings: Sendable {
    var apiBaseURL: URL
    /// `~/Library/Application Support/leverage`, or `LEVERAGE_SUPPORT_DIR`.
    var supportFolder: URL
    var runnerPath: String
    /// When set, the only folder a provider's tool is looked for in (PV-3).
    var toolDir: String?
    /// The helper's environment, without the helper's token.
    var environment: [String: String]
    /// The loopback provider address the helper's own `ProviderHTTP`
    /// accepted, which only a development helper outside an app bundle can
    /// have; the runner is given it, and validates it again, so that its
    /// token sign-in probe reaches the same stand-in (FR-074). Nil in every
    /// shipped helper, which refuses the override at startup.
    var providerAPIBase: URL?

    #if LEVERAGE_MANAGED_IMAGE_REHEARSAL || LEVERAGE_PUBLIC_RELEASE
    /// The folder of the helper's own executable, where the bundled pusher
    /// sits; the signed image builder is in the bundle's `Helpers/`.
    var managedImageToolsFolder: URL? = nil
    #endif

    var home: String { environment[EnvironmentKeys.home] ?? NSHomeDirectory() }
    /// `<support folder>/logs`, where each run's output goes (CL-29).
    var logsFolder: URL { supportFolder.appendingPathComponent("logs", isDirectory: true) }
    /// `<support folder>/work`, where the runner makes task folders (CL-7).
    var workRoot: URL { supportFolder.appendingPathComponent("work", isDirectory: true) }
}

/// The helper's inputs: its environment (plan §2.4) and its token, which
/// the app writes as the first line of its standard input and never into
/// its environment (`LocalChannel.readHelperToken`). It fails closed
/// without the helper's token (PK-4).
struct HelperConfiguration: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Failure: Error, Equatable {
        case missingHelperToken
        /// A public build was given a local API address other than the
        /// compiled-in one (`HostedEndpoints.localAPI`).
        case apiAddressRefused
    }

    let settings: HelperSettings
    let helperToken: String
    let readTimeout: Duration
    let providerHTTP: ProviderHTTP

    /// `executablePath` is the helper's own program; the runner is looked
    /// for beside it unless `LEVERAGE_RUNNER_PATH` names it.
    init(
        helperToken token: String, environment: [String: String], executablePath: String,
        publicRelease: Bool = HostedEndpoints.isPublicRelease
    ) throws {
        guard !token.isEmpty else { throw Failure.missingHelperToken }
        guard let apiBaseURL = HostedEndpoints.localAPI(environment: environment, publicRelease: publicRelease) else {
            throw Failure.apiAddressRefused
        }
        helperToken = token
        providerHTTP = try ProviderHTTP(executableURL: URL(fileURLWithPath: executablePath), environment: environment)
        let configuredLimit = environment[EnvironmentKeys.readTimeoutSeconds].flatMap(Int.init)
        readTimeout = .seconds(configuredLimit.flatMap { (1...15).contains($0) ? $0 : nil } ?? 15)

        func value(_ name: String) -> String? {
            environment[name].flatMap { $0.isEmpty ? nil : $0 }
        }
        let home = value(EnvironmentKeys.home) ?? NSHomeDirectory()
        let support = value(EnvironmentKeys.supportDir)
            ?? "\(home)/Library/Application Support/leverage"
        let runner = value(EnvironmentKeys.runnerPath)
            ?? URL(fileURLWithPath: executablePath).deletingLastPathComponent()
                .appendingPathComponent("LeverageRunner").path
        var own = environment
        // Never set by the app; a stray value is not handed on.
        own[EnvironmentKeys.helperToken] = nil
        own[EnvironmentKeys.providerAPIBase] = nil
        if publicRelease {
            // A public build reads these from nowhere but its own code.
            own[EnvironmentKeys.hostingURL] = nil
            own[EnvironmentKeys.dockerPath] = nil
        }
        let common = HelperSettings(
            apiBaseURL: apiBaseURL,
            supportFolder: URL(fileURLWithPath: support, isDirectory: true),
            runnerPath: runner,
            toolDir: value(EnvironmentKeys.toolDir),
            environment: own,
            providerAPIBase: providerHTTP.loopbackOverride)
        #if LEVERAGE_MANAGED_IMAGE_REHEARSAL || LEVERAGE_PUBLIC_RELEASE
        var diagnostic = common
        let bundledTools = URL(fileURLWithPath: executablePath).deletingLastPathComponent()
        #if LEVERAGE_MANAGED_IMAGE_REHEARSAL && LEVERAGE_PUBLIC_RELEASE
        #error("The private image rehearsal cannot be compiled into a public release")
        #elseif LEVERAGE_MANAGED_CANDIDATE && LEVERAGE_PUBLIC_RELEASE
        #error("The managed workspace installer and the public release are separate build configurations")
        #elseif LEVERAGE_MANAGED_CANDIDATE || LEVERAGE_PUBLIC_RELEASE
        // The managed installer and the public build have no Docker: they
        // build only with the image builder and pusher bundled with them,
        // and report bundled_image_tools_unavailable when those are missing.
        diagnostic.managedImageToolsFolder = bundledTools
        #else
        if !publicRelease { diagnostic.managedImageToolsFolder = bundledTools }
        #endif
        settings = diagnostic
        #else
        settings = common
        #endif
    }

    var description: String {
        "HelperConfiguration(api: \(settings.apiBaseURL.absoluteString), support: \(settings.supportFolder.path), "
            + "runner: \(settings.runnerPath), helperToken: [removed])"
    }

    var debugDescription: String { description }
}

/// How long the helper waits and how often it looks. `standard` is what it
/// runs with; tests shorten them.
struct HelperTimings: Sendable {
    /// Between two looks at a status or for a tool (CL-19).
    var lookEvery: Duration = .seconds(2)
    /// Between two test prompts where the prompt is the look (PV-4).
    var promptEvery: Duration = .seconds(15)
    /// The longest wait for the owner to sign in or install (CL-19).
    var waitAtMost: Duration = .seconds(600)
    /// The limit of a version or status command (PV-3).
    var commandLimit: Duration = .seconds(10)
    /// The limit of one `LeverageRunner probe`.
    var probeLimit: Duration = .seconds(300)
    /// The limit of one installer run.
    var installLimit: Duration = .seconds(600)
    /// How long a stopped runner is given before its group is ended (CL-23).
    var stopGrace: Duration = StopTimings.runnerStopGrace
    /// The pause after a failed call; never more than 2 seconds (CL-31).
    var pauseAfterError: Duration = .seconds(1)
    /// The `wait` of `GET /v1/helper/next`.
    var longPollSeconds: Int = 30
    /// A run's log is replaced when it passes this size (CL-29).
    var logLimitBytes: Int = 5 << 20
    /// How often a run's log size is looked at.
    var logCheckEvery: Duration = .seconds(60)

    var readLimit: Duration = .seconds(15)
    /// Longest time a queued usage read may wait for a concurrency slot before
    /// being dropped so a read starting right at the cutoff still finishes
    /// (`70s + 15s = 85s`) with margin inside the server's 90-second
    /// `PICKUP_TIMEOUT` and result delivery window.
    var readQueueLimit: Duration = .seconds(70)

    static let standard = HelperTimings()
}

/// The helper's exit codes.
enum HelperExitCode {
    /// Stopped by a signal, or because the app is gone.
    static let stopped: Int32 = 0
    /// The configuration was not usable.
    static let configuration: Int32 = 2
    /// The helper's token was ended (`401`); the app issues another (PK-4).
    static let unauthorized: Int32 = 3

    static func code(for end: LoopEnd) -> Int32 {
        switch end {
        case .unauthorized: unauthorized
        case .cancelled: stopped
        }
    }
}
