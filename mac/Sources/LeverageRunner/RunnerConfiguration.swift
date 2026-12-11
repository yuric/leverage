import Foundation
import LeverageKit

/// Why the runner will not start. Each names the variable or value at
/// fault, never a value that could be a secret.
enum RunnerConfigurationError: Error, Equatable, CustomStringConvertible {
    /// A variable that must be set is missing or empty.
    case missing(String)
    case notAbsolute(String)
    /// Unknown seat role.
    case unsupportedRole(String)
    /// Not one of the four logins.
    case unsupportedProvider(String)
    /// Claude or Codex with no account folder of Leverage's own, and the
    /// developer switch not set (PV-6).
    case noAccountFolder(Provider)
    case accountFolderMissing(String)
    case invalidTimeout(String)
    /// The provider is not run in this role: its harness cannot review.
    /// agy's plan mode did not answer a plain prompt in WP11's step 0 (CL-8).
    case reviewerNotOffered(Provider)
    /// The harness runs on a runtime this runner does not have (ADR 0022):
    /// today, Leverage's own loop.
    case runtimeNotBuilt(harness: String, runtime: String)
    /// The variable does not hold an id.
    case notAnIdentifier(String)
    /// Both a task and a review to continue.
    case twoWorksToContinue
    /// Work the seat's role does not do: a task for a reviewer, a review
    /// for a builder.
    case workNotForRole(String)
    /// `LEVERAGE_CREDENTIAL_KIND` is neither `login` nor `api_token`.
    case unsupportedCredentialKind(String)
    /// No usable seat token arrived as the first line of standard input.
    /// The reason never holds a byte of what was read.
    case seatToken(StandardInputLine.Failure)
    /// The first line of standard input is not a seat token (`lvs_`).
    case notSeatToken
    /// A run on an API token got no usable token on its standard input
    /// (FR-069). The reason never holds a byte of what was read.
    case providerToken(ProviderSecret.ReadFailure)
    /// The credential kind is not the provider's kind: a token for a login
    /// provider, or a login for a token provider.
    case credentialKindNotProviders(provider: Provider, kind: CredentialKind)
    /// A run on an API token with no model: a token carries one (FR-082).
    case noTokenModel(Provider)
    /// A run on an API token whose model has no catalog price, so its spend
    /// cannot be computed (FR-077, ADR 0024 item 15).
    case unpricedModel(provider: Provider, model: String)
    /// A run on an API token whose model does not support tools, which is
    /// never a seat's model (ADR 0024 item 14).
    case modelWithoutTools(provider: Provider, model: String)
    /// `LEVERAGE_RUN_SPEND_CEILING` is not a decimal amount above 0.
    case invalidSpendCeiling(String)
    /// The harness's translation does not drive the tool the helper found.
    case toolVersionRefused(String)

    var description: String {
        switch self {
        case .missing(let name): "\(name) is not set"
        case .notAbsolute(let name): "\(name) is not an absolute path"
        case .unsupportedRole(let role): "the role \(role) is not run by this runner"
        case .unsupportedProvider(let provider): "\(provider) is not a login this runner drives"
        case .noAccountFolder(let provider):
            "\(provider.rawValue) needs the account folder Leverage made (\(EnvironmentKeys.settingsDir))"
        case .accountFolderMissing(let path): "the account folder \(path) does not exist"
        case .invalidTimeout(let value): "\(EnvironmentKeys.toolTimeoutSeconds) is not a positive number: \(value)"
        case .reviewerNotOffered(let provider): "\(provider.rawValue) is not offered as a reviewer yet"
        case .runtimeNotBuilt(let harness, let runtime):
            "the harness \(harness) runs on \(runtime), which this runner does not have yet"
        case .notAnIdentifier(let name): "\(name) is not an id"
        case .twoWorksToContinue:
            "\(EnvironmentKeys.continueTaskID) and \(EnvironmentKeys.continueReviewID) are both set"
        case .workNotForRole(let name): "\(name) is not work for this seat's role"
        case .unsupportedCredentialKind(let kind):
            "\(EnvironmentKeys.credentialKind) is not a credential kind this runner takes: \(kind)"
        case .seatToken(let failure):
            failure.description(
                naming: "seat token", limit: RunnerConfiguration.seatTokenLimit,
                timeout: RunnerConfiguration.seatTokenTimeout)
        case .notSeatToken: "the first line on standard input is not a seat token"
        case .providerToken(let failure):
            failure.description(
                naming: "API token", limit: ProviderSecret.maximumBytes, timeout: ProviderSecret.readTimeout)
        case .credentialKindNotProviders(let provider, let kind):
            "\(provider.rawValue) has no credential of kind \(kind.rawValue)"
        case .noTokenModel(let provider):
            "a run on a \(provider.rawValue) API token needs its model (\(EnvironmentKeys.model))"
        case .unpricedModel(let provider, let model):
            "\(model) has no price in the model catalog for \(provider.rawValue), so a run's spend cannot be computed"
        case .modelWithoutTools(let provider, let model):
            "\(model) of \(provider.rawValue) does not support tools, which a run needs"
        case .invalidSpendCeiling(let value):
            "\(EnvironmentKeys.runSpendCeiling) is not an amount above 0: \(value)"
        case .toolVersionRefused(let reason): reason
        }
    }
}

/// What the runner's arguments ask for: a seat's run (none), the probe, the
/// version, or the eval harness (milestone 4 plan section 2.2).
enum RunnerSubcommand: Equatable, Sendable {
    case seat
    case probe
    case version
    /// `eval` and the arguments after it, for `EvalRun`.
    case eval([String])
    case unknown(String)

    /// `arguments` without the program's own name.
    init(arguments: [String]) {
        switch arguments.first {
        case nil: self = .seat
        case "probe": self = .probe
        case "--version": self = .version
        case "eval": self = .eval(Array(arguments.dropFirst()))
        case let other?: self = .unknown(other)
        }
    }
}

/// The runtime-neutral part of a run (ADR 0022): the credential's provider,
/// the harness that carries out the work, the seat's model and effort, the
/// time limit, and the folders. The part that depends on how the harness
/// runs is `runtime`. The probe and the eval harness need only this; a
/// seat's run needs `RunnerConfiguration`, which holds it.
struct RunConfiguration: Sendable, Equatable {
    /// A seat's tool run (plan §2.4).
    static let defaultTimeoutSeconds = 1800
    /// The probe's one test prompt: the inventory's probes took 6 to 7
    /// seconds and ran under a 120-second limit.
    static let probeTimeoutSeconds = 120

    let provider: Provider
    /// The one harness that accepts the provider's credential.
    let harness: Harness
    let model: String?
    let effort: String?
    let timeoutSeconds: Int
    let supportFolder: String
    /// The runner's own environment without any Leverage variable: what
    /// the tool's allow-list takes `HOME`, `TMPDIR`, `LANG` and `USER` from.
    let parentEnvironment: [String: String]
    /// The settings of the harness's runtime.
    let runtime: RuntimeSettings
    /// The run's API token, read once from standard input when
    /// `LEVERAGE_CREDENTIAL_KIND` is `api_token`; nil for a login (FR-069).
    /// It reaches a tool only through `ToolSettings.keyEnvironment`.
    let providerToken: ProviderSecret?
    /// `<support folder>/runs/<run id>`, with a fresh id, for a run on an
    /// API token; nil for a login. Only the path: the seat's run makes the
    /// folder with `RunFolders.create` and removes it when the run ends
    /// (ADR 0024 item 4).
    let runFolder: URL?
    /// The catalog prices of a run on an API token's model; nil for a login,
    /// whose spend is 0 (FR-077, ADR 0024 item 15).
    let pricing: RunPricing?
    /// The per-run spend ceiling of a run on an API token, from
    /// `LEVERAGE_RUN_SPEND_CEILING`; nil when none is set, and then no run
    /// is stopped for its spend (ADR 0024 item 16).
    let spendCeiling: Decimal?
    /// The tool version the helper read (`LEVERAGE_TOOL_VERSION`), nil when
    /// it gave none: a harness's subagent facts hold only on the version
    /// they were checked on (FR-221).
    let toolVersion: String?

    /// `readProviderToken` is called once, and only for a run on an API
    /// token, after everything else is read. A run on a token is refused
    /// before any tool starts when its model has no catalog price or does
    /// not support tools, and any run when the harness's translation does
    /// not drive the tool version the helper found.
    init(
        environment: [String: String], defaultTimeout: Int = RunConfiguration.defaultTimeoutSeconds,
        readProviderToken: () throws -> ProviderSecret = { try ProviderSecret.readLine(from: STDIN_FILENO) }
    ) throws {
        func value(_ name: String) -> String? {
            environment[name].flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        }
        let credentialKind = try Self.credentialKind(in: environment)

        guard let providerName = value(EnvironmentKeys.provider) else {
            throw RunnerConfigurationError.missing(EnvironmentKeys.provider)
        }
        guard let provider = Provider(rawValue: providerName),
              let harness = ProviderTables.generated.harness(for: provider)?.harness
        else {
            throw RunnerConfigurationError.unsupportedProvider(providerName)
        }
        guard provider.kind == credentialKind else {
            throw RunnerConfigurationError.credentialKindNotProviders(provider: provider, kind: credentialKind)
        }
        let runtime = try RuntimeSettings(
            runtime: harness.descriptor.runtime, harness: harness, provider: provider, environment: environment,
            credentialKind: credentialKind)
        if let reason = HarnessTranslations.translation(for: harness, provider: provider)
            .refusal(toolVersion: value(EnvironmentKeys.toolVersion)) {
            throw RunnerConfigurationError.toolVersionRefused(reason)
        }

        var timeout = defaultTimeout
        if let text = value(EnvironmentKeys.toolTimeoutSeconds) {
            guard let seconds = Int(text), seconds > 0 else { throw RunnerConfigurationError.invalidTimeout(text) }
            timeout = seconds
        }

        let model = value(EnvironmentKeys.model)
        switch credentialKind {
        case .login:
            pricing = nil
            spendCeiling = nil
        case .apiToken:
            pricing = try Self.pricing(provider: provider, model: model)
            spendCeiling = try value(EnvironmentKeys.runSpendCeiling).map(Self.spendCeiling(_:))
        }

        let home = environment[EnvironmentKeys.home] ?? NSHomeDirectory()
        self.provider = provider
        self.harness = harness
        self.model = model
        toolVersion = value(EnvironmentKeys.toolVersion)
        effort = value(EnvironmentKeys.effort)
        timeoutSeconds = timeout
        supportFolder = value(EnvironmentKeys.supportDir) ?? "\(home)/Library/Application Support/leverage"
        parentEnvironment = environment.filter { !$0.key.hasPrefix("LEVERAGE_") }
        switch credentialKind {
        case .login:
            providerToken = nil
            runFolder = nil
        case .apiToken:
            do {
                providerToken = try readProviderToken()
            } catch let failure as ProviderSecret.ReadFailure {
                throw RunnerConfigurationError.providerToken(failure)
            }
            runFolder = RunFolders.folder(supportFolder: supportFolder, runID: UUID())
        }
        self.runtime = runtime.completed(
            parentEnvironment: parentEnvironment, supportFolder: supportFolder, providerToken: providerToken)
    }

    /// The prices of a token run on `model`: its provider's catalog entry,
    /// which must exist and support tools (FR-077, ADR 0024 items 14, 15).
    static func pricing(provider: Provider, model: String?) throws -> RunPricing {
        guard let model else { throw RunnerConfigurationError.noTokenModel(provider) }
        guard let entry = ModelCatalog.tokenEntry(for: provider)?.model(model) else {
            throw RunnerConfigurationError.unpricedModel(provider: provider, model: model)
        }
        guard entry.supportsTools else {
            throw RunnerConfigurationError.modelWithoutTools(provider: provider, model: model)
        }
        return RunPricing(price: entry.price)
    }

    /// The contract's decimal string (`run_spend_ceiling`: up to eight whole
    /// digits and six decimals), above 0.
    static func spendCeiling(_ text: String) throws -> Decimal {
        let pattern = #"^(0|[1-9][0-9]{0,7})(\.[0-9]{1,6})?$"#
        guard text.range(of: pattern, options: .regularExpression) != nil,
              let amount = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), amount > 0
        else { throw RunnerConfigurationError.invalidSpendCeiling(text) }
        return amount
    }

    /// The run's credential kind: `login` when the variable is absent.
    static func credentialKind(in environment: [String: String]) throws -> CredentialKind {
        guard let text = environment[EnvironmentKeys.credentialKind]?.trimmingCharacters(in: .whitespaces),
              !text.isEmpty
        else { return .login }
        guard let kind = CredentialKind(rawValue: text) else {
            throw RunnerConfigurationError.unsupportedCredentialKind(text)
        }
        return kind
    }

    /// The command-line tool's settings, or nil for a run that has no tool.
    var tool: ToolSettings? {
        switch runtime {
        case .cliTool(let tool): tool
        }
    }

    var home: String { parentEnvironment[EnvironmentKeys.home] ?? NSHomeDirectory() }
}

/// The part of a run that depends on its harness's runtime (ADR 0022).
/// Only `cli_tool` is built: a `leverage_loop` harness is refused when the
/// configuration is read, so it has no case yet.
enum RuntimeSettings: Sendable, Equatable {
    case cliTool(ToolSettings)

    /// The settings `runtime` needs, read from the environment, or the
    /// refusal of a runtime this runner does not have.
    init(
        runtime: HarnessRuntime, harness: Harness, provider: Provider, environment: [String: String],
        credentialKind: CredentialKind = .login
    ) throws {
        switch runtime {
        case .cliTool:
            self = .cliTool(try ToolSettings(
                provider: provider, environment: environment, credentialKind: credentialKind))
        case .leverageLoop:
            throw RunnerConfigurationError.runtimeNotBuilt(harness: harness.rawValue, runtime: runtime.rawValue)
        }
    }

    /// With what comes from the neutral part: the tool's whole environment.
    fileprivate func completed(
        parentEnvironment: [String: String], supportFolder: String, providerToken: ProviderSecret?
    ) -> RuntimeSettings {
        switch self {
        case .cliTool(let tool):
            .cliTool(tool.with(
                parentEnvironment: parentEnvironment, supportFolder: supportFolder, providerToken: providerToken))
        }
    }
}

/// A command-line harness's settings for one run: the tool, the account
/// folder it reads, the environment it is given (CL-10), and for a run on
/// an API token the token, which only `keyEnvironment` hands on (FR-069).
struct ToolSettings: Sendable, Equatable {
    let entry: ProviderEntry
    let toolPath: String
    /// The account's settings folder; nil when a descriptor declares no
    /// account folder variable, or under the developer switch (PV-6).
    let accountFolder: String?
    let toolDir: String?
    /// The tool's whole environment (CL-10), from the one home of it. It
    /// never holds the API token: a harness adds `keyEnvironment` itself.
    private(set) var toolEnvironment: [String: String] = [:]
    /// The run's API token; nil for a login.
    private(set) var providerToken: ProviderSecret?

    /// A run on an API token reads no account folder: its credential is
    /// the token, so the folder rule is only a login's.
    init(provider: Provider, environment: [String: String], credentialKind: CredentialKind = .login) throws {
        func value(_ name: String) -> String? {
            environment[name].flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        }

        guard let entry = ProviderCatalog.entry(for: provider.rawValue) else {
            throw RunnerConfigurationError.unsupportedProvider(provider.rawValue)
        }
        guard let toolPath = value(EnvironmentKeys.toolPath) else {
            throw RunnerConfigurationError.missing(EnvironmentKeys.toolPath)
        }
        guard toolPath.hasPrefix("/") else { throw RunnerConfigurationError.notAbsolute(EnvironmentKeys.toolPath) }

        var accountFolder: String?
        if credentialKind == .login, entry.accountFolderVariable.value != nil {
            if let folder = value(EnvironmentKeys.settingsDir) {
                var isFolder: ObjCBool = false
                guard folder.hasPrefix("/"),
                      FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue
                else { throw RunnerConfigurationError.accountFolderMissing(folder) }
                accountFolder = folder
            } else if environment[EnvironmentKeys.devToolLogin] != "1" {
                throw RunnerConfigurationError.noAccountFolder(provider)
            }
        }
        self.entry = entry
        self.toolPath = toolPath
        self.accountFolder = accountFolder
        toolDir = value(EnvironmentKeys.toolDir)
    }

    fileprivate func with(
        parentEnvironment: [String: String], supportFolder: String, providerToken: ProviderSecret?
    ) -> ToolSettings {
        var settings = self
        settings.providerToken = providerToken
        settings.toolEnvironment = ProviderCatalog.toolEnvironment(
            for: entry, from: parentEnvironment,
            toolFolder: (toolPath as NSString).deletingLastPathComponent,
            accountFolder: accountFolder, supportFolder: supportFolder, toolDir: toolDir)
        return settings
    }
}

/// A seat's run, from the environment the helper's launcher gives it
/// (plan §2.4) and the seat token, the first line of its standard input.
/// The token is never in the runner's environment: any process of the same
/// user can read another's startup environment. It fails closed: no seat
/// token, no run.
struct RunnerConfiguration: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The longest seat token read, in bytes, without its line feed.
    static let seatTokenLimit = 1 << 10
    /// How long the runner waits for the seat token's line at start.
    static let seatTokenTimeout: Duration = .seconds(5)
    /// Every seat token the server issues starts with it.
    static let seatTokenPrefix = "lvs_"

    let apiBaseURL: URL
    let seatToken: String
    let role: SeatRole
    /// The run's neutral part and its runtime's settings.
    let run: RunConfiguration
    /// Where a task with no work reference gets its folder (CL-7).
    let workRoot: URL
    /// The credential the run is on; nil for a seat that connects on its
    /// own, whose runs detect nothing (HM-19).
    let credentialID: UUID?
    /// The work the run is started to continue (HD-9).
    let continuing: WorkToContinue?
    /// The seat's id, set by the helper; nil keeps the run's unsent mention
    /// cost reports in memory only.
    let seatID: UUID?

    /// `readSeatToken` is called once, before `readProviderToken`: the
    /// helper writes the seat token's line first, then a run on an API
    /// token's line (FR-069).
    init(
        environment: [String: String],
        readSeatToken: () throws -> String = { try Self.readSeatToken(from: STDIN_FILENO) },
        readProviderToken: () throws -> ProviderSecret = { try ProviderSecret.readLine(from: STDIN_FILENO) }
    ) throws {
        guard let roleName = environment[EnvironmentKeys.seatRole], !roleName.isEmpty else {
            throw RunnerConfigurationError.missing(EnvironmentKeys.seatRole)
        }
        // A dedicated Reviewer needs a login with a working review mode.
        // General can build and run jobs even when the login cannot review (GA-9).
        guard let role = SeatRole(rawValue: roleName) else {
            throw RunnerConfigurationError.unsupportedRole(roleName)
        }
        let token: String
        do {
            token = try readSeatToken()
        } catch let failure as StandardInputLine.Failure {
            throw RunnerConfigurationError.seatToken(failure)
        }
        guard token.hasPrefix(Self.seatTokenPrefix) else { throw RunnerConfigurationError.notSeatToken }
        let run = try RunConfiguration(environment: environment, readProviderToken: readProviderToken)
        if role == .reviewer, !run.harness.descriptor.canReview {
            throw RunnerConfigurationError.reviewerNotOffered(run.provider)
        }

        apiBaseURL = Configuration(environment: environment).apiBaseURL
        seatToken = token
        self.role = role
        self.run = run
        if let root = environment[EnvironmentKeys.workRoot], !root.isEmpty {
            workRoot = URL(fileURLWithPath: root, isDirectory: true)
        } else {
            workRoot = URL(fileURLWithPath: run.supportFolder, isDirectory: true)
                .appendingPathComponent("work", isDirectory: true)
        }
        credentialID = try Self.identifier(EnvironmentKeys.credentialID, in: environment)
        seatID = try Self.identifier(EnvironmentKeys.seatID, in: environment)
        let task = try Self.identifier(EnvironmentKeys.continueTaskID, in: environment)
        let review = try Self.identifier(EnvironmentKeys.continueReviewID, in: environment)
        switch (task, review) {
        case (nil, nil):
            continuing = nil
        case (let task?, nil):
            guard role.actsAs(.builder) else {
                throw RunnerConfigurationError.workNotForRole(EnvironmentKeys.continueTaskID)
            }
            continuing = .task(task)
        case (nil, let review?):
            guard role.actsAs(.reviewer) else {
                throw RunnerConfigurationError.workNotForRole(EnvironmentKeys.continueReviewID)
            }
            // General on Gemini still needs the ID to give the review back.
            continuing = .review(review)
        case (_?, _?):
            throw RunnerConfigurationError.twoWorksToContinue
        }
    }

    /// The seat token: the first line of `fd`.
    static func readSeatToken(from fd: Int32) throws -> String {
        try StandardInputLine.read(from: fd, limit: seatTokenLimit, timeout: seatTokenTimeout)
    }

    /// The id a variable holds; nil when it is absent or empty.
    private static func identifier(_ name: String, in environment: [String: String]) throws -> UUID? {
        guard let text = environment[name]?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        guard let id = UUID(uuidString: text) else { throw RunnerConfigurationError.notAnIdentifier(name) }
        return id
    }

    var description: String {
        "RunnerConfiguration(api: \(apiBaseURL.absoluteString), role: \(role.rawValue), "
            + "provider: \(run.provider.rawValue), credential: \(credentialID?.contractString ?? "none"), "
            + "continuing: \(continuing.map(Self.describe) ?? "nothing"), seat token: [removed]"
            + (run.providerToken == nil ? "" : ", API token: [removed]") + ")"
    }

    private static func describe(_ work: WorkToContinue) -> String {
        switch work {
        case .task(let id): "task \(id.contractString)"
        case .review(let id): "review \(id.contractString)"
        }
    }

    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}
