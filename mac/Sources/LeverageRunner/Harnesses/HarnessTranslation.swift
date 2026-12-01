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
    func arguments(_ input: TranslationInput) -> [String]
    /// The answer, from a run that exited 0 by itself.
    func read(standardOutput: Data, outputFile: Data?) throws -> ToolAnswer
}

enum HarnessTranslations {
    /// The translation of `harness`. The switch names every harness and has
    /// no `default`, so a harness added to the contract does not compile
    /// until its translation exists (FR-068). A harness on Leverage's own
    /// loop would have none; none exists yet.
    static func translation(for harness: Harness) -> any HarnessTranslation {
        switch harness {
        case .agy: AgyTranslation()
        case .claudeCode: ClaudeCodeTranslation()
        case .codex: CodexTranslation()
        case .grok: GrokTranslation()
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

    /// The Boolean value of a JSON field, or nil.
    static func flag(_ value: Any?) -> Bool? {
        switch value {
        case let flag as Bool: flag
        case let number as NSNumber: number.boolValue
        default: nil
        }
    }
}
