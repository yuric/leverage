import Foundation
import LeverageKit

/// What one run of a harness's tool is given.
struct TranslationInput: Sendable {
    let prompt: String
    let folder: String
    let purpose: ToolPurpose
    /// Nil for the probe's check, which runs on the tool's defaults.
    let model: String?
    let effort: String?
    /// Where the tool writes its last message, for a tool that does.
    let outputFile: String?
    let timeoutSeconds: Int
    /// The credential's provider, whose descriptor a harness that runs a
    /// token reads (its chat base address, ADR 0024 item 3).
    var provider: Provider? = nil
    /// The run's own folder, `<support>/runs/<id>`, for a run on an API
    /// token; nil for a login (ADR 0024 item 4).
    var runFolder: String? = nil
    /// Folders outside the work folder a build may read: the earlier runs'
    /// transcripts (FR-201). A harness that needs a flag to read outside
    /// its folder passes one for each; an isolated invocation gets none.
    var readableFolders: [String] = []
    /// The way the runner turns the tool's subagents off for this run
    /// (FR-221), nil to leave them as the tool has them. An isolated
    /// invocation never gets one: its arguments do not change.
    var subagentsOff: SubagentOffWay? = nil
    var buildCommands: [String] = []
}

/// What one line of a tool's standard output says while the tool runs
/// (FR-077, ADR 0024 items 11 and 15).
enum OutputLine: Equatable, Sendable {
    /// Nothing the driver acts on.
    case nothing
    /// One request's usage: the driver adds its spend to the run's total.
    case usage(RunUsage)
    /// A reply the run must not wait out, such as a provider's rate limit
    /// the tool would retry for minutes: the driver stops the tool at once
    /// and the detector judges what it printed.
    case stopNow
}

/// One command-line harness's translation (ADR 0022, PRD FR-068): its
/// arguments for each purpose and the reading of its answer (PV-2), and,
/// as its `Detector`, its limit and sign-out rules (HD-7). Each lives in
/// `Harnesses/<Harness>/<Harness>Translation.swift`, so that an output
/// format and the rules that read it change together. A translation does
/// no I/O: `ProcessToolDriver` runs the tool. Its detector reads only a
/// tool run's record (`RunEvidence.process`); any other evidence is
/// `failed` to it.
protocol HarnessTranslation: Detector {
    /// Whether the tool writes its answer to a file whose path it is given.
    var usesOutputFile: Bool { get }
    /// Whether the prompt goes on the tool's standard input, which is then
    /// closed, instead of in an argument. The default is false: the prompt
    /// is an argument and standard input is /dev/null.
    var promptOnStandardInput: Bool { get }
    func arguments(_ input: TranslationInput) -> [String]
    /// The tool's whole environment for one run (CL-10). The default is the
    /// tool's allow-listed environment; a harness that runs a token adds
    /// the key variable here, and nowhere else (FR-069).
    func environment(_ input: TranslationInput, tool: ToolSettings) -> [String: String]
    /// What one line of standard output says. The default is `.nothing`.
    /// The driver reads each line while the tool runs when the prompt goes
    /// on standard input, and sums the usage lines of every finished run,
    /// so that a priced run's spend is the sum of its requests' (FR-077).
    func watch(line: Data) -> OutputLine
    /// Why the runner does not drive the tool of this version, or nil when
    /// it does. `version` is what the helper read from `--version`, nil
    /// when it gave none. The default refuses nothing.
    func refusal(toolVersion version: String?) -> String?
    /// The answer, from a run that exited 0 by itself.
    func read(standardOutput: Data, outputFile: Data?) throws -> ToolAnswer
    /// What the tool's standard output shows of one run, for the run's
    /// transcript (FR-200): the agent's text, the tool calls and their
    /// results where the output shows them, and the provider's session or
    /// thread id where it names one. It reads a finished run and a failed
    /// one alike; `outputFile` is the answer file of a tool that writes one,
    /// nil when there is none. Output it cannot read gives no entries. It
    /// has no default, so a harness added to the contract does not compile
    /// until it says what its output shows.
    func transcript(standardOutput: Data, outputFile: Data?) -> HarnessTranscript
    /// The transcript note of a failed run no rule of the harness names,
    /// or nil. The default is nil: the driver's own failure note says it.
    func stoppedNote(_ run: ToolRunRecord) -> String?
    /// Bounded provider or tool diagnostic extracted from a failed run for
    /// post-sign-in `test_prompt` failures. Default reads the last non-empty
    /// line of standard error (or standard output).
    func failureDetail(_ run: ToolRunRecord) -> String?
}

/// What one tool run's output showed, read by its harness's translation
/// for the run's transcript (FR-200). The text is the tool's, as it printed
/// it: `TranscriptRecorder` redacts, cuts and numbers it before it is sent.
struct HarnessTranscript: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let kind: TranscriptEntryKind
        let text: String

        init(_ kind: TranscriptEntryKind, _ text: String) {
            self.kind = kind
            self.text = text
        }
    }

    /// The provider tool's own session or thread id, when the output names one.
    var threadID: String?
    var entries: [Entry]

    struct Command: Equatable, Sendable {
        let line: String
        let exitStatus: Int?
    }
    var commands: [Command] = []

    init(threadID: String? = nil, entries: [Entry] = []) {
        self.threadID = threadID
        self.entries = entries
    }

    /// Output the translation could not read.
    static let unreadable = HarnessTranscript()

    /// This transcript with `note` as a last note entry, when there is one.
    func noting(_ note: String?) -> HarnessTranscript {
        guard let note else { return self }
        var copy = self
        copy.entries.append(.init(.note, note))
        return copy
    }
}

/// The invocation of a mention reply or a recommendation (FR-131): text only,
/// in a new folder, never with a build's flags, whatever purpose it is given.
/// Its harness descriptor says how far it is isolated: verified, when the
/// maintainer's check recorded that file, shell and MCP tools, hooks and
/// plugins are off; or best-effort, what the tool offers, which the owner
/// accepted on 2026-12-03 for all five harnesses and no check has verified:
/// read-only flags on Claude Code, Codex, opencode and Grok, none on
/// Antigravity, which runs with full tools. `ProcessToolDriver` keeps the child's
/// environment to variables the harness's ordinary run would hold, without
/// the seat token; the runner process itself still holds that token.
protocol IsolatedHarnessTranslation: HarnessTranslation {
    func isolatedArguments(_ input: TranslationInput) -> [String]
    func isolatedEnvironment(_ input: TranslationInput, tool: ToolSettings) -> [String: String]
}

extension IsolatedHarnessTranslation {
    func isolatedEnvironment(_ input: TranslationInput, tool: ToolSettings) -> [String: String] {
        tool.toolEnvironment
    }
}

extension TranslationInput {
    /// The same run with another purpose: an isolated invocation is built
    /// from a read-only purpose's arguments, never from a build's.
    func with(purpose: ToolPurpose) -> TranslationInput {
        TranslationInput(
            prompt: prompt, folder: folder, purpose: purpose, model: model, effort: effort, outputFile: outputFile,
            timeoutSeconds: timeoutSeconds, provider: provider, runFolder: runFolder)
    }
}

extension HarnessTranslation {
    var promptOnStandardInput: Bool { false }
    func environment(_ input: TranslationInput, tool: ToolSettings) -> [String: String] { tool.toolEnvironment }
    func watch(line: Data) -> OutputLine { .nothing }
    func refusal(toolVersion version: String?) -> String? { nil }
    func stoppedNote(_ run: ToolRunRecord) -> String? { nil }
    func failureDetail(_ run: ToolRunRecord) -> String? { HarnessTranslations.defaultFailureDetail(run) }
}

enum HarnessTranslations {
    /// The translation of `harness` for a credential of `provider`. The
    /// switch names every harness and has no `default`, so a harness added
    /// to the contract does not compile until its translation exists
    /// (FR-068). A harness on Leverage's own loop would have none; none
    /// exists yet. A harness that runs tokens judges a failed request by
    /// the provider's `http_outcomes` (FR-067), so it is given the
    /// provider; with nil it has no rules, and every reply is a failure.
    static func translation(for harness: Harness, provider: Provider? = nil) -> any HarnessTranslation {
        switch harness {
        case .agy: AgyTranslation()
        case .claudeCode: ClaudeCodeTranslation()
        case .codex: CodexTranslation()
        case .grok: GrokTranslation()
        case .opencode: OpenCodeTranslation(provider: provider)
        }
    }

    /// The model and effort flags, each only when set.
    static func flags(model: (String, String?), effort: (String, String?)?) -> [String] {
        var flags: [String] = []
        if let value = model.1 { flags += [model.0, value] }
        if let effort, let value = effort.1 { flags += [effort.0, value] }
        return flags
    }

    /// A JSON object, or nil.
    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The largest usage figure read: the bound `JSONValue.intValue` uses,
    /// under which every whole number is exact as a Double.
    static let largestCount = 9_000_000_000_000_000

    /// The whole-number value of a JSON field, or 0. A tool's output is
    /// untrusted, so a figure that is negative, not whole, not finite or
    /// past `largestCount` is no count and reads as 0; converting it would
    /// end the runner on a number such as `1e30`. Each form is asked for,
    /// since JSONSerialization on Linux may not hand back an NSNumber.
    static func count(_ value: Any?) -> Int {
        let number: Double
        switch value {
        case let whole as Int: return (0...largestCount).contains(whole) ? whole : 0
        case let double as Double: number = double
        case let other as NSNumber: number = other.doubleValue
        default: return 0
        }
        guard number.isFinite, number >= 0, number <= Double(largestCount), number.rounded() == number
        else { return 0 }
        return Int(number)
    }

    /// The sum, or the largest whole number when it would pass it: a sum of
    /// counts never ends the runner.
    static func sum(_ first: Int, _ second: Int) -> Int {
        let (sum, overflow) = first.addingReportingOverflow(second)
        guard overflow else { return sum }
        return first < 0 ? Int.min : Int.max
    }

    /// A usage object's input and output tokens. No tool's reply read
    /// today is known to give cache tokens or a cost, so none is read.
    static func usage(_ usage: Any?) -> RunUsage {
        let usage = usage as? [String: Any]
        return RunUsage(inputTokens: count(usage?["input_tokens"]), outputTokens: count(usage?["output_tokens"]))
    }

    /// A JSON value as compact text with sorted keys, for a transcript
    /// entry: a string as it is, anything else as JSON with its slashes
    /// left as they are, so that the transcript's redaction finds a URL;
    /// nil for nothing.
    static func text(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let text = value as? String { return text }
        // Written inside an array so that a bare number or Boolean is valid;
        // the brackets are taken off again.
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(
                withJSONObject: [value], options: [.sortedKeys, .withoutEscapingSlashes]),
              let wrapped = String(data: data, encoding: .utf8)
        else { return String(describing: value) }
        return String(wrapped.dropFirst().dropLast())
    }

    /// The text of a non-empty string field, or nil.
    static func string(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text
    }

    /// The trimmed non-empty text of a JSON string value, or nil.
    static func trimmedNonEmpty(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Last non-empty line in `stderr`, else `stdout`.
    static func defaultFailureDetail(_ run: ToolRunRecord) -> String? {
        lastNonEmptyLine(in: run.errorText) ?? lastNonEmptyLine(in: run.outputText)
    }

    /// Last line with non-whitespace characters, trimmed.
    static func lastNonEmptyLine(in text: String) -> String? {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { !$0.isEmpty }
    }

    /// The Boolean value of a JSON field, or nil.
    static func flag(_ value: Any?) -> Bool? {
        switch value {
        case let flag as Bool: flag
        case let number as NSNumber: number.boolValue
        default: nil
        }
    }
}
