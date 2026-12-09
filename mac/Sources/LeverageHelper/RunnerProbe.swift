import Foundation
import LeverageKit

/// What `TestPrompting` learns from a single test prompt run: whether it
/// answered `ready`, and on failure a bounded, sanitized diagnostic when the
/// runner's probe emitted one.
struct ProbeOutcome: Equatable, Sendable {
    let answered: Bool
    let detail: String?

    init(answered: Bool, detail: String? = nil) {
        self.answered = answered
        self.detail = detail
    }
}

/// The answering check of a login: one short test prompt gets an answer
/// (L602). Also Gemini's sign-in check, which has no status command (PV-3).
protocol TestPrompting: Sendable {
    func answers(_ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?, settings: HelperSettings) async
        -> Bool
    func probe(_ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?, settings: HelperSettings) async
        -> ProbeOutcome
}

extension TestPrompting {
    func probe(_ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?, settings: HelperSettings) async
        -> ProbeOutcome {
        ProbeOutcome(answered: await answers(entry, tool: tool, accountFolder: accountFolder, settings: settings))
    }
}

/// The runner's environment (CL-10, §2.4): the system variables a tool
/// needs, which the runner passes on through `ProviderCatalog.toolEnvironment`,
/// and the run's own inputs. Never the helper's token, never the developer
/// switch of PV-6; the seat token only when a run is started with one.
enum RunnerEnvironment {
    /// What the runner takes from the helper's environment.
    static let passed = [
        EnvironmentKeys.home, EnvironmentKeys.tmpdir, EnvironmentKeys.lang, EnvironmentKeys.user,
        EnvironmentKeys.toolTimeoutSeconds,
    ]

    static func build(
        settings: HelperSettings, provider: String, tool: LocatedTool, accountFolder: URL?,
        setting extra: [String: String] = [:]
    ) -> [String: String] {
        var values = [
            EnvironmentKeys.path: "/usr/bin:/bin",
            EnvironmentKeys.provider: provider,
            EnvironmentKeys.toolPath: tool.path,
            // The runner refuses a tool version its harness's translation
            // does not drive (opencode before 2, ADR 0024 item 1).
            EnvironmentKeys.toolVersion: tool.version,
            EnvironmentKeys.supportDir: settings.supportFolder.path,
            EnvironmentKeys.workRoot: settings.workRoot.path,
        ]
        if let accountFolder { values[EnvironmentKeys.settingsDir] = accountFolder.path }
        if let toolDir = settings.toolDir { values[EnvironmentKeys.toolDir] = toolDir }
        // Only the override the helper's own executor accepted, never one
        // read from elsewhere: a shipped helper has none (FR-074).
        if let base = settings.providerAPIBase { values[EnvironmentKeys.providerAPIBase] = base.absoluteString }
        values.merge(extra) { _, set in set }
        return Subprocess.environment(allowing: passed, from: settings.environment, setting: values)
    }
}

/// `LeverageRunner probe`: the runner runs one test prompt with the seat's
/// driver and exits 0 when it was answered (plan §2.2), so the four drivers
/// live in the runner only.
struct RunnerProbe: TestPrompting {
    private struct ErrorLine: Decodable {
        let error: String
    }

    let timings: HelperTimings

    func answers(_ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?, settings: HelperSettings) async
        -> Bool {
        await probe(entry, tool: tool, accountFolder: accountFolder, settings: settings).answered
    }

    func probe(_ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?, settings: HelperSettings) async
        -> ProbeOutcome {
        let request = SubprocessRequest(
            executable: settings.runnerPath, arguments: ["probe"],
            environment: RunnerEnvironment.build(
                settings: settings, provider: entry.id, tool: tool, accountFolder: accountFolder),
            timeLimit: timings.probeLimit, gracePeriod: timings.stopGrace)
        guard let result = try? await Subprocess.run(request) else { return ProbeOutcome(answered: false) }
        if result.succeeded { return ProbeOutcome(answered: true) }
        let sensitivePaths = Redaction.pathSecrets([
            accountFolder?.path, settings.supportFolder.path, settings.environment[EnvironmentKeys.home],
            FileManager.default.homeDirectoryForCurrentUser.path,
        ])
        let detail = Self.parseErrorDetail(from: result.standardOutput, removing: sensitivePaths)
        return ProbeOutcome(answered: false, detail: detail)
    }

    static func parseErrorDetail(from standardOutput: Data, removing secrets: [String]) -> String? {
        let text = String(decoding: standardOutput, as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let decoded = try? JSONDecoder().decode(ErrorLine.self, from: Data(trimmed.utf8))
            else { continue }
            return Redaction.sanitizeErrorDetail(decoded.error, removing: secrets)
        }
        return nil
    }
}
