import Foundation
import LeverageKit

/// What a tool run is for. It decides what the tool may do (CL-8): a build
/// may edit files in its folder, a review and the answering check may not.
enum ToolPurpose: String, Sendable, CaseIterable {
    /// The answering check of the add flow and of `LeverageRunner probe`,
    /// and a job's run (milestone 4): read-only, no `--mode plan`.
    case check
    case build
    case review
    /// Inspect an approved action’s condition before Start action.
    case inspect
}

/// The text a tool answered, the usage its output gives (none where it
/// gives none, CL-11), and the spend of a run on an API token, priced from
/// the model catalog (FR-077); 0 for a login. A tool run's answer also
/// carries what its output showed, read by the harness's translation for
/// the run's transcript (FR-200); nil when no output was read.
struct ToolAnswer: Equatable, Sendable {
    let text: String
    let usage: RunUsage
    var spend: Decimal = 0
    var transcript: HarnessTranscript? = nil
}

/// How a tool run failed. A failure is a release (CL-22) unless
/// `Interruption` reads the run as a limit or a sign-out (HD-5). The tool's
/// own output is never logged, only this; what its harness's translation
/// reads of it goes to the run's transcript (FR-200).
enum ToolFailure: Error, Equatable, Sendable, CustomStringConvertible {
    case couldNotStart(String)
    case exited(Int32)
    case signaled(Int32)
    case timedOut
    /// The output says the run failed (`is_error`, a status that is not
    /// `SUCCESS`, a failed turn, the signed-out text).
    case reportedError
    case unreadableOutput
    /// The runner stopped a run on an API token because its spend reached
    /// the per-run ceiling (FR-077, ADR 0024 item 16), with the tokens and
    /// the spend of the requests that finished. It is no interruption: the
    /// builder reports it with `run_ceiling_reached` and the server holds
    /// the task for the owner.
    case spendCeilingReached(tokens: Int, spend: Decimal)

    var description: String {
        switch self {
        case .couldNotStart(let reason): "the tool could not start (\(reason))"
        case .exited(let code): "the tool exited with code \(code)"
        case .signaled(let signal): "the tool ended on signal \(signal)"
        case .timedOut: "the tool ran past its time limit"
        case .reportedError: "the tool reported an error"
        case .unreadableOutput: "the tool's output could not be read"
        case .spendCeilingReached(_, let spend): "the run's spend, \(spend) US dollars, reached its ceiling"
        }
    }

    /// Whether the runner stopped the run at its spend ceiling.
    var isSpendCeiling: Bool {
        if case .spendCeilingReached = self { return true }
        return false
    }
}

/// How one tool run ended: the answer, or the failure with the run's
/// evidence when the tool ran at all: a command-line tool's record, or a
/// failed provider request's (ADR 0022). The evidence goes to
/// `Interruption` (plan §2.2), and to the driver's `transcript(of:)`, which
/// reads what the run's transcript keeps of it (FR-200); the record itself
/// is never logged, kept or sent.
enum ToolRun: Equatable, Sendable {
    case answered(ToolAnswer)
    /// The evidence is nil when the tool did not start.
    case failed(ToolFailure, RunEvidence?)
}

/// One tool run: the prompt, the folder, what it is for, and the limits a
/// caller may set on it (milestone 4 plan section 2.2, RD-34).
struct ToolRunRequest: Equatable, Sendable {
    let prompt: String
    let folder: URL
    let purpose: ToolPurpose
    /// The run's own time limit in whole seconds: a job's ends 10 seconds
    /// before its `run_due_at`. It never lengthens the configuration's
    /// limit; nil is the configuration's.
    let timeLimitSeconds: Int?
    /// Whether the seat's model and effort are passed. A build and a review
    /// pass them; the probe's answering check never does; a job's check run
    /// does, so that the model the owner chose judges (RV-5).
    let seatModel: Bool
    /// Folders outside `folder` the tool may read: a build's earlier runs'
    /// transcripts (FR-201). Empty for anything else.
    let readableFolders: [URL]
    /// What the server's subagents switch says about this run (FR-219).
    let subagents: SubagentPermission
    let buildCommands: [String]

    init(
        prompt: String, folder: URL, purpose: ToolPurpose, timeLimitSeconds: Int? = nil, seatModel: Bool? = nil,
        readableFolders: [URL] = [], subagents: SubagentPermission = .asBefore, buildCommands: [String] = []
    ) {
        self.prompt = prompt
        self.folder = folder
        self.purpose = purpose
        self.timeLimitSeconds = timeLimitSeconds
        self.seatModel = seatModel ?? (purpose != .check)
        self.readableFolders = readableFolders
        self.subagents = subagents
        self.buildCommands = purpose == .build ? ProjectChecks.validated(buildCommands) : []
    }

    /// The same run with another prompt.
    func with(prompt: String) -> ToolRunRequest {
        ToolRunRequest(
            prompt: prompt, folder: folder, purpose: purpose, timeLimitSeconds: timeLimitSeconds, seatModel: seatModel,
            readableFolders: readableFolders, subagents: subagents, buildCommands: buildCommands)
    }
}

/// Runs one prompt in a folder. `execute` gives the answer or the failure
/// with its record; cancelling the calling task ends the tool and
/// everything it started, and throws `CancellationError`, the one error it
/// throws.
protocol ToolDriver: Sendable {
    var supportsProjectChecks: Bool { get }
    func verifyProjectTool() async -> Bool
    func execute(_ request: ToolRunRequest) async throws -> ToolRun
    /// What `run`, one of this driver's runs, paid for (FR-077): an answer's
    /// tokens and spend, a run stopped at its ceiling's, and for a run on an
    /// API token that failed part way, the requests it finished. The default
    /// reports a failure other than the ceiling as nothing, as a login's is.
    func spent(by run: ToolRun) -> RunSpent
    /// What `run`, one of this driver's runs, showed of itself for its
    /// transcript (FR-200): an answer's own, and for a failure the reading
    /// of its output by the harness's translation; nil when there was no
    /// output to read, as for a tool that never started. The default reads
    /// an answer's and no failure's.
    func transcript(of run: ToolRun) -> HarnessTranscript?
    /// What the run of `request` does with the tool's subagents (FR-219,
    /// FR-221). The default leaves them as the tool has them.
    func subagentDecision(for request: ToolRunRequest) -> SubagentDecision
    /// Whether the prompt of `request` may say the tool can start
    /// subagents (FR-219): the switch allows them in this run and they are
    /// left as the tool has them. The default is a login's.
    func invitesSubagents(_ request: ToolRunRequest) -> Bool
}

/// A verified invocation that exposes no file, shell, MCP or seat API tools to the model.
protocol IsolatedToolDriver: ToolDriver {
    func executeIsolated(_ request: ToolRunRequest) async throws -> ToolRun
}

extension ToolRun {
    /// What the run itself states it paid for: an answer's tokens and
    /// spend, or a ceiling stop's; nothing for any other failure.
    var reported: RunSpent {
        switch self {
        case .answered(let answer): RunSpent(tokens: answer.usage.tokens, spend: answer.spend)
        case .failed(.spendCeilingReached(let tokens, let spend), _): RunSpent(tokens: tokens, spend: spend)
        case .failed: .none
        }
    }
}

extension ToolDriver {
    var supportsProjectChecks: Bool { false }
    func verifyProjectTool() async -> Bool { false }
    func spent(by run: ToolRun) -> RunSpent { run.reported }

    func subagentDecision(for request: ToolRunRequest) -> SubagentDecision { .asTheToolHasThem }

    func invitesSubagents(_ request: ToolRunRequest) -> Bool {
        request.subagents == .allowed && subagentDecision(for: request) == .asTheToolHasThem
    }

    func transcript(of run: ToolRun) -> HarnessTranscript? {
        guard case .answered(let answer) = run else { return nil }
        return answer.transcript
    }
    /// A run with the configuration's limit, and the seat's model unless it
    /// is the answering check (milestone 2's form).
    func execute(prompt: String, in folder: URL, purpose: ToolPurpose) async throws -> ToolRun {
        try await execute(ToolRunRequest(prompt: prompt, folder: folder, purpose: purpose))
    }

    /// The answer, or the failure thrown as a `ToolFailure` (the probe's
    /// and milestone 2's form).
    func run(prompt: String, in folder: URL, purpose: ToolPurpose) async throws -> ToolAnswer {
        switch try await execute(prompt: prompt, in: folder, purpose: purpose) {
        case .answered(let answer): return answer
        case .failed(let failure, _): throw failure
        }
    }
}

/// Runs a harness's tool as a child process: the allow-listed
/// environment, standard input closed (or holding only the prompt, for a
/// translation that reads it there), the work folder as its folder, the
/// time limit, and the whole process group ended on a stop (CL-10, CL-23).
/// What the tool is given and how its answer is read is the harness's
/// translation. A run on an API token is priced from the model catalog and
/// stopped once its spend reaches the per-run ceiling (FR-077).
struct ProcessToolDriver: ToolDriver {
    /// The run's neutral part: the model, effort and time limit it passes.
    let run: RunConfiguration
    /// The command-line tool it starts.
    let tool: ToolSettings
    /// The run's harness's translation (FR-068).
    let translation: any HarnessTranslation

    init(run: RunConfiguration, tool: ToolSettings, translation: (any HarnessTranslation)? = nil) {
        self.run = run
        self.tool = tool
        self.translation = translation ?? HarnessTranslations.translation(for: run.harness, provider: run.provider)
    }

    var supportsProjectChecks: Bool {
        ProjectChecks.verified(run.harness, run.toolVersion)
    }

    // A long-lived seat can outlast an update of the CLI at its configured path.
    func verifyProjectTool() async -> Bool {
        guard supportsProjectChecks, let probe = try? await Subprocess.run(SubprocessRequest(
            executable: tool.toolPath, arguments: ["--version"], environment: tool.toolEnvironment,
            timeLimit: .seconds(5), gracePeriod: .seconds(1))), probe.succeeded else { return false }
        return ProjectChecks.verified(run.harness, String(decoding: probe.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The most bytes of prompt a tool run is started with, whatever it is
    /// for. A tool gets the prompt as one argument, and the Mac refuses to
    /// start a program whose arguments and environment pass `ARG_MAX`
    /// (1 MiB): a prompt over this limit would fail to start every time
    /// (milestone 4 review, finding 9). The server's limits on task text
    /// make such a prompt rare, not impossible: they count characters, not
    /// bytes, and not the evidence rows and review notes a task gathers.
    static let promptByteLimit = 512 * 1024

    /// Why the prompt is not run, or nil when it fits.
    static func tooLong(_ prompt: String) -> String? {
        let bytes = prompt.utf8.count
        guard bytes > promptByteLimit else { return nil }
        return "the prompt is \(bytes) bytes, over the \(promptByteLimit) a tool's argument may hold"
    }

    func execute(_ request: ToolRunRequest) async throws -> ToolRun {
        try await execute(request, isolated: nil)
    }

    fileprivate func execute(_ request: ToolRunRequest, isolated: (any IsolatedHarnessTranslation)?) async throws
        -> ToolRun {
        try Task.checkCancellation()
        let prompt = request.prompt
        // Refused here, with a reason that names the sizes, where the Mac
        // would only answer `E2BIG`. A build, a review and an outward
        // action reach this check; a job asks first (`JobToolRun`).
        if let reason = Self.tooLong(prompt) { return .failed(.couldNotStart(reason), nil) }
        // Codex writes its last message to a file of its own, kept outside the
        // work folder and removed after the run.
        var scratch: URL?
        if translation.usesOutputFile {
            let base = run.parentEnvironment[EnvironmentKeys.tmpdir].map { URL(fileURLWithPath: $0) }
                ?? FileManager.default.temporaryDirectory
            let made = base.appendingPathComponent("leverage-run-\(UUID().uuidString.lowercased())")
            do {
                try FileManager.default.createDirectory(
                    at: made, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } catch {
                return .failed(.couldNotStart("no folder for the tool's answer"), nil)
            }
            scratch = made
        }
        defer { if let scratch { try? FileManager.default.removeItem(at: scratch) } }
        let outputFile = scratch?.appendingPathComponent("last-message.txt")

        let subprocess = subprocess(for: request, outputFile: outputFile, isolated: isolated)

        let result: SubprocessResult
        var stoppedFor: OutputLine?
        do {
            if translation.promptOnStandardInput {
                (result, stoppedFor) = try await watched(subprocess, prompt: prompt)
            } else {
                result = try await Subprocess.run(subprocess)
            }
        } catch let error as SubprocessError {
            return .failed(.couldNotStart(Self.reason(error)), nil)
        } catch is SubprocessInputError {
            return .failed(.couldNotStart("the prompt could not be written to the tool"), nil)
        }
        // A stop the driver made for the tool's own output is no stop of
        // the run; any other is.
        let record = RunEvidence.process(ToolRunRecord(result))
        if Task.isCancelled || (result.endedBy == .stop && stoppedFor == nil) {
            guard isolated != nil else { throw CancellationError() }
            // Keep usage observed before canceling an isolated invocation for its attempt's receipt.
            return .failed(.reportedError, record)
        }
        switch stoppedFor {
        case .usage?:
            // The per-run ceiling: nothing to judge (FR-077).
            var meter = SpendMeter(pricing: run.pricing, ceiling: run.spendCeiling)
            for line in result.standardOutput.split(separator: UInt8(ascii: "\n")) {
                if case .usage(let request) = translation.watch(line: Data(line)) { meter.add(request) }
            }
            return .failed(.spendCeilingReached(tokens: meter.usage.tokens, spend: meter.spend), nil)
        case .stopNow?:
            return .failed(.reportedError, record)
        case .nothing?, nil:
            break
        }
        if result.endedBy == .timeLimit { return .failed(.timedOut, record) }
        switch result.termination {
        case .signaled(let signal): return .failed(.signaled(signal), record)
        case .exited(let code) where code != 0: return .failed(.exited(code), record)
        case .exited: break
        }
        let written = outputFile.flatMap { try? Data(contentsOf: $0) }
        do {
            let answer = try translation.read(standardOutput: result.standardOutput, outputFile: written)
            let spend = run.pricing?.spend(ofOutput: result.standardOutput, translation: translation) ?? 0
            return .answered(ToolAnswer(
                text: answer.text, usage: answer.usage, spend: spend,
                transcript: translation.transcript(standardOutput: result.standardOutput, outputFile: written)))
        } catch let failure as ToolFailure {
            return .failed(failure, record)
        }
    }

    /// A build or a review decides by its harness's subagent facts (FR-219,
    /// FR-221); the answering check and a job's run, read-only, as before.
    func subagentDecision(for request: ToolRunRequest) -> SubagentDecision {
        guard request.purpose == .build || request.purpose == .review else { return .asTheToolHasThem }
        return SubagentPolicy.decide(
            facts: run.harness.descriptor.subagents, permission: request.subagents,
            tokenRun: run.pricing != nil, toolVersion: run.toolVersion)
    }

    /// A token run is invited only when its harness's usage reading is
    /// shown, on this tool version, to include subagents, so that the spend
    /// meter sees them (FR-219, FR-221, ADR 0046).
    func invitesSubagents(_ request: ToolRunRequest) -> Bool {
        guard request.subagents == .allowed, subagentDecision(for: request) == .asTheToolHasThem else { return false }
        return run.pricing == nil
            || SubagentPolicy.readsUsage(run.harness.descriptor.subagents, toolVersion: run.toolVersion)
    }

    /// A failed run on an API token paid for every request it finished
    /// before the failure: their tokens and spend, metered from the tool's
    /// output as a finished run's are (FR-077). A login's failed run, and a
    /// run that never started, report nothing, as before.
    func spent(by toolRun: ToolRun) -> RunSpent {
        guard case .failed(let failure, let evidence) = toolRun, !failure.isSpendCeiling, let pricing = run.pricing,
              case .process(let record)? = evidence
        else { return toolRun.reported }
        var meter = SpendMeter(pricing: pricing, ceiling: nil)
        for line in record.standardOutput.split(separator: UInt8(ascii: "\n")) {
            if case .usage(let request) = translation.watch(line: Data(line)) { meter.add(request) }
        }
        return RunSpent(tokens: meter.usage.tokens, spend: meter.spend)
    }

    /// A failed run's output, read by the harness's translation for the
    /// run's transcript (FR-200); an answer carries its own. A run with no
    /// tool output (one that never started, one stopped at its spend
    /// ceiling, a provider request's) has none.
    func transcript(of toolRun: ToolRun) -> HarnessTranscript? {
        switch toolRun {
        case .answered(let answer): answer.transcript
        case .failed(_, .process(let record)?):
            translation.transcript(standardOutput: record.standardOutput, outputFile: nil)
                .noting(translation.stoppedNote(record))
        case .failed: nil
        }
    }

    /// Runs a tool that reads its prompt from standard input: the prompt is
    /// written once and the input closed, and each line of standard output
    /// is read while it runs. A line that says to stop, or a request that
    /// brings the run's spend to its ceiling, stops the tool and its group
    /// at once; the result says which (`.stopNow`, or `.usage` for the
    /// ceiling). Cancelling the calling task stops the tool.
    private func watched(_ subprocess: SubprocessRequest, prompt: String) async throws
        -> (SubprocessResult, OutputLine?) {
        let child = try await Subprocess.start(subprocess, input: Data(prompt.utf8))
        return await withTaskCancellationHandler {
            var meter = SpendMeter(pricing: run.pricing, ceiling: run.spendCeiling)
            var stoppedFor: OutputLine?
            while let line = await child.readLine() {
                guard stoppedFor == nil else { continue }
                switch translation.watch(line: line) {
                case .nothing:
                    continue
                case .usage(let request):
                    meter.add(request)
                    if meter.reachedCeiling {
                        stoppedFor = .usage(meter.usage)
                        child.stop()
                    }
                case .stopNow:
                    stoppedFor = .stopNow
                    child.stop()
                }
            }
            return (await child.wait(), stoppedFor)
        } onCancel: {
            child.stop()
        }
    }

    /// The tool's process for `request`: its program, its arguments from
    /// the harness's translation, its whole environment, the work folder,
    /// and the time limit. `outputFile` is where a tool that writes its
    /// answer to a file is told to write it.
    func subprocess(for request: ToolRunRequest, outputFile: URL?, isolated: (any IsolatedHarnessTranslation)? = nil)
        -> SubprocessRequest {
        let seat = request.seatModel
        // A caller's limit (a job's, RD-34) only ever shortens the run.
        let seconds = max(1, min(request.timeLimitSeconds ?? run.timeoutSeconds, run.timeoutSeconds))
        // A run on an API token always passes its model: the token's model
        // is its credential's, and the run is priced on it (FR-077, FR-082).
        let model = seat || run.pricing != nil ? run.model : nil
        var input = TranslationInput(
            prompt: request.prompt, folder: request.folder.path, purpose: request.purpose,
            model: model, effort: seat ? run.effort : nil,
            outputFile: outputFile?.path, timeoutSeconds: seconds, provider: run.provider,
            runFolder: run.runFolder?.path, readableFolders: request.readableFolders.map(\.path))
        if isolated == nil, case .turnedOff(let way, _) = subagentDecision(for: request) { input.subagentsOff = way }
        if isolated == nil, supportsProjectChecks { input.buildCommands = request.buildCommands }
        let arguments = isolated?.isolatedArguments(input) ?? translation.arguments(input)
        let environment: [String: String]
        if let isolated {
            // An isolated run holds no variable its harness's ordinary run
            // would not: the allow-listed environment and what the
            // translation itself sets, such as opencode's own state folders
            // and switches. Of the runner's LEVERAGE_ variables only a
            // token's key variable passes, and never the seat token.
            let allowed = Set(tool.toolEnvironment.keys).union(translation.environment(input, tool: tool).keys)
            let key = tool.providerToken == nil ? nil : run.harness.descriptor.tool?.keyVariable?.value
            environment = isolated.isolatedEnvironment(input, tool: tool).filter {
                allowed.contains($0.key) && $0.key != EnvironmentKeys.seatToken
                    && (!$0.key.hasPrefix("LEVERAGE_") || $0.key == key)
            }
        } else {
            environment = translation.environment(input, tool: tool)
        }
        return SubprocessRequest(
            executable: tool.toolPath, arguments: arguments, environment: environment,
            workingDirectory: request.folder.path, timeLimit: .seconds(seconds))
    }

    private static func reason(_ error: SubprocessError) -> String {
        switch error {
        case .notAbsolute: "the path is not absolute"
        case .notExecutable: "the program is missing or cannot be run"
        case .startFailed(let call, let errno): "\(call) failed with \(errno)"
        }
    }
}

/// Keep ordinary work and isolated work on separate entry points. A harness
/// gets one when its reply isolation is verified or best-effort (FR-131;
/// the owner allowed best-effort on 2026-12-03).
struct IsolatedProcessToolDriver: IsolatedToolDriver {
    let process: ProcessToolDriver
    private let translation: any IsolatedHarnessTranslation

    init?(_ process: ProcessToolDriver, descriptor: HarnessDescriptor) {
        guard descriptor.harness == process.run.harness, descriptor.replyIsolation != .none,
              let translation = process.translation as? any IsolatedHarnessTranslation else { return nil }
        self.process = process
        self.translation = translation
    }

    func execute(_ request: ToolRunRequest) async throws -> ToolRun {
        try await process.execute(request)
    }

    func executeIsolated(_ request: ToolRunRequest) async throws -> ToolRun {
        try await process.execute(request, isolated: translation)
    }

    var supportsProjectChecks: Bool { process.supportsProjectChecks }
    func verifyProjectTool() async -> Bool { await process.verifyProjectTool() }
    func spent(by run: ToolRun) -> RunSpent { process.spent(by: run) }
    func transcript(of run: ToolRun) -> HarnessTranscript? { process.transcript(of: run) }
    func subagentDecision(for request: ToolRunRequest) -> SubagentDecision { process.subagentDecision(for: request) }
    func invitesSubagents(_ request: ToolRunRequest) -> Bool { process.invitesSubagents(request) }
}

/// The driver of a run, chosen by its harness's runtime (ADR 0022): the
/// process driver for a command-line tool, with its isolated entry point when
/// the harness takes replies (FR-131). `main`, `Probe` and `EvalRun`
/// each take their driver from here.
enum RunDrivers {
    static func driver(for run: RunConfiguration) throws -> any ToolDriver {
        switch run.runtime {
        case .cliTool(let tool):
            let process = ProcessToolDriver(run: run, tool: tool)
            return IsolatedProcessToolDriver(process, descriptor: run.harness.descriptor) ?? process
        }
    }
}
