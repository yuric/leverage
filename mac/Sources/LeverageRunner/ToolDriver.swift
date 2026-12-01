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
}

/// The text a tool answered and the usage its output gives (none where it
/// gives none, CL-11).
struct ToolAnswer: Equatable, Sendable {
    let text: String
    let usage: RunUsage
}

/// How a tool run failed. A failure is a release (CL-22) unless
/// `Interruption` reads the run as a limit or a sign-out (HD-5); the tool's
/// own output is never kept or logged, only this.
enum ToolFailure: Error, Equatable, Sendable, CustomStringConvertible {
    case couldNotStart(String)
    case exited(Int32)
    case signaled(Int32)
    case timedOut
    /// The output says the run failed (`is_error`, a status that is not
    /// `SUCCESS`, a failed turn, the signed-out text).
    case reportedError
    case unreadableOutput

    var description: String {
        switch self {
        case .couldNotStart(let reason): "the tool could not start (\(reason))"
        case .exited(let code): "the tool exited with code \(code)"
        case .signaled(let signal): "the tool ended on signal \(signal)"
        case .timedOut: "the tool ran past its time limit"
        case .reportedError: "the tool reported an error"
        case .unreadableOutput: "the tool's output could not be read"
        }
    }
}

/// How one tool run ended: the answer, or the failure with the run's
/// evidence when the tool ran at all: a command-line tool's record, or a
/// failed provider request's (ADR 0022). The evidence goes to
/// `Interruption` and to nobody else (plan §2.2): it is never logged, kept
/// or sent.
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

    init(prompt: String, folder: URL, purpose: ToolPurpose, timeLimitSeconds: Int? = nil, seatModel: Bool? = nil) {
        self.prompt = prompt
        self.folder = folder
        self.purpose = purpose
        self.timeLimitSeconds = timeLimitSeconds
        self.seatModel = seatModel ?? (purpose != .check)
    }
}

/// Runs one prompt in a folder. `execute` gives the answer or the failure
/// with its record; cancelling the calling task ends the tool and
/// everything it started, and throws `CancellationError`, the one error it
/// throws.
protocol ToolDriver: Sendable {
    func execute(_ request: ToolRunRequest) async throws -> ToolRun
}

extension ToolDriver {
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
/// environment, standard input closed, the work folder as its folder, the
/// time limit, and the whole process group ended on a stop (CL-10, CL-23).
/// What the tool is given and how its answer is read is the harness's
/// translation.
struct ProcessToolDriver: ToolDriver {
    /// The run's neutral part: the model, effort and time limit it passes.
    let run: RunConfiguration
    /// The command-line tool it starts.
    let tool: ToolSettings
    /// The run's harness's translation (FR-068).
    let translation: any HarnessTranslation

    init(run: RunConfiguration, tool: ToolSettings) {
        self.run = run
        self.tool = tool
        translation = HarnessTranslations.translation(for: run.harness)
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

        let subprocess = subprocess(for: request, outputFile: outputFile)

        let result: SubprocessResult
        do {
            result = try await Subprocess.run(subprocess)
        } catch let error as SubprocessError {
            return .failed(.couldNotStart(Self.reason(error)), nil)
        }
        if Task.isCancelled || result.endedBy == .stop { throw CancellationError() }
        let record = RunEvidence.process(ToolRunRecord(result))
        if result.endedBy == .timeLimit { return .failed(.timedOut, record) }
        switch result.termination {
        case .signaled(let signal): return .failed(.signaled(signal), record)
        case .exited(let code) where code != 0: return .failed(.exited(code), record)
        case .exited: break
        }
        let written = outputFile.flatMap { try? Data(contentsOf: $0) }
        do {
            return .answered(try translation.read(standardOutput: result.standardOutput, outputFile: written))
        } catch let failure as ToolFailure {
            return .failed(failure, record)
        }
    }

    /// The tool's process for `request`: its program, its arguments from
    /// the harness's translation, its whole environment, the work folder,
    /// and the time limit. `outputFile` is where a tool that writes its
    /// answer to a file is told to write it.
    func subprocess(for request: ToolRunRequest, outputFile: URL?) -> SubprocessRequest {
        let seat = request.seatModel
        // A caller's limit (a job's, RD-34) only ever shortens the run.
        let seconds = max(1, min(request.timeLimitSeconds ?? run.timeoutSeconds, run.timeoutSeconds))
        let input = TranslationInput(
            prompt: request.prompt, folder: request.folder.path, purpose: request.purpose,
            model: seat ? run.model : nil, effort: seat ? run.effort : nil,
            outputFile: outputFile?.path, timeoutSeconds: seconds)
        return SubprocessRequest(
            executable: tool.toolPath, arguments: translation.arguments(input), environment: tool.toolEnvironment,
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

/// The driver of a run, chosen by its harness's runtime (ADR 0022): the
/// process driver for a command-line tool. `main`, `Probe` and `EvalRun`
/// each take their driver from here.
enum RunDrivers {
    static func driver(for run: RunConfiguration) throws -> any ToolDriver {
        switch run.runtime {
        case .cliTool(let tool): ProcessToolDriver(run: run, tool: tool)
        }
    }
}
