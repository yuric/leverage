import Foundation
import LeverageKit

/// What a builder's tool run answered (CL-6).
enum BuilderAnswer: Equatable, Sendable {
    case downgrade(String)
    case evidence(String)
    case cannot(String)
    case access(String)
    /// No marker line, or an evidence marker with nothing after it.
    case none
}

/// What a reviewer's tool run answered: the builder criteria that failed,
/// by number, and the notes.
struct ReviewAnswer: Equatable, Sendable {
    let failed: [Int]
    let notes: String?
}

/// What a reviewer's tool run answered for a whole task with no builder
/// criteria.
struct ReviewWholeTaskAnswer: Equatable, Sendable {
    enum Verdict: Equatable, Sendable {
        case pass
        case fail
    }

    let verdict: Verdict
    let notes: String?
}

/// Marker lines out of a tool's answer. Only lines are read, never the
/// tool's structured output, and a line counts only when it starts with
/// the marker (after spaces and the `*` or `` ` `` a model may wrap it in).
enum AnswerParser {
    /// The longest evidence or reason kept.
    static let maximumLength = 2000

    /// The last evidence or cannot line of the answer.
    static func builder(_ text: String, unblocking: Bool = false) -> BuilderAnswer {
        for line in lines(text).reversed() {
            if unblocking, let reason = value(of: line, after: Prompts.downgradeMarker) {
                return reason.isEmpty ? .none : .downgrade(reason)
            }
            if let value = value(of: line, after: Prompts.evidenceMarker) {
                return value.isEmpty ? .none : .evidence(value)
            }
            if let access = value(of: line, after: Prompts.accessMarker, limit: nil) {
                return access.isEmpty ? .none : .access(access)
            }
            if let value = value(of: line, after: Prompts.cannotMarker, limit: nil) {
                return .cannot(value)
            }
            let cannot = Prompts.cannotMarker.dropLast()
            if line == cannot || (line.hasPrefix(cannot) && line.dropFirst(cannot.count).first?.isWhitespace == true),
               let value = value(of: line, after: String(cannot), limit: nil) {
                return .cannot(value)
            }
        }
        return .none
    }

    static func questionSolutions(_ text: String) -> [QuestionSolution] {
        let options = lines(text).compactMap { value(of: $0, after: Prompts.solutionMarker, limit: nil) }
        guard (2...3).contains(options.count), options.allSatisfy({
            (1...200).contains($0.unicodeScalars.count) && !$0.contains("\0")
        }) else { return BuilderSolutionCopy.question }
        return options.map(QuestionSolution.init(text:))
    }

    /// An `https` address with a host is a link; anything else is a note
    /// locating the proof inside the work reference.
    static func evidence(_ value: String) -> EvidenceInput {
        if let url = URL(string: value), url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
           !value.contains(where: \.isWhitespace) {
            return EvidenceInput(kind: .link, value: value)
        }
        return EvidenceInput(kind: .note, value: value)
    }

    /// A verdict for every expected number, or nil: a missing number, or one
    /// answered both ways, makes the answer unreadable (a release, CL-22).
    /// Numbers the prompt did not name are ignored.
    static func reviewer(_ text: String, expecting numbers: [Int]) -> ReviewAnswer? {
        var verdicts: [Int: Bool] = [:]
        var notes: String?
        for line in lines(text) {
            if let value = value(of: line, after: Prompts.notesMarker) {
                if !value.isEmpty { notes = value }
                continue
            }
            guard let rest = value(of: line, after: Prompts.criterionMarker),
                  let match = rest.wholeMatch(of: /(\d+)\s*:\s*(?i:(PASS|FAIL))\b.*/),
                  let number = Int(match.output.1) else { continue }
            let passed = match.output.2.uppercased() == "PASS"
            if let earlier = verdicts[number], earlier != passed { return nil }
            verdicts[number] = passed
        }
        guard numbers.allSatisfy({ verdicts[$0] != nil }) else { return nil }
        return ReviewAnswer(failed: numbers.filter { verdicts[$0] == false }, notes: notes)
    }

    /// A whole-task verdict (`LEVERAGE-VERDICT: PASS` or `FAIL`) for tasks
    /// with no builder criteria; returns nil when missing, malformed, hedged,
    /// or contradictory. Lines inside Markdown fenced code blocks or
    /// blockquotes are ignored.
    static func reviewerWholeTask(_ text: String) -> ReviewWholeTaskAnswer? {
        var verdict: ReviewWholeTaskAnswer.Verdict?
        var notes: String?
        for line in unquotedLines(text) {
            if let value = value(of: line, after: Prompts.notesMarker) {
                if !value.isEmpty { notes = value }
                continue
            }
            guard let rest = value(of: line, after: Prompts.verdictMarker) else { continue }
            if rest.firstRange(of: /\b(?i:PASS)\b/) != nil && rest.firstRange(of: /\b(?i:FAIL)\b/) != nil {
                return nil
            }
            guard let match = rest.wholeMatch(of: /(?i:(PASS|FAIL))(?:\s*$|[.,;!\s\-—:(\[].*)/) else { continue }
            let parsed: ReviewWholeTaskAnswer.Verdict = match.output.1.uppercased() == "PASS" ? .pass : .fail
            if let earlier = verdict, earlier != parsed { return nil }
            verdict = parsed
        }
        guard let verdict else { return nil }
        return ReviewWholeTaskAnswer(verdict: verdict, notes: notes)
    }

    /// The probe's check: the answer is the one word "ready".
    static func isReady(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased() == "ready"
    }

    private static let wrappingChars = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "*`"))

    private static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { line in
            line.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "*`>")))
        }
    }

    private static func unquotedLines(_ text: String) -> [String] {
        var kept: [String] = []
        var activeFence: (char: Character, count: Int)?
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for raw in normalized.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmedLeading = raw.drop(while: \.isWhitespace)
            if let fence = activeFence {
                let runCount = trimmedLeading.prefix(while: { $0 == fence.char }).count
                if runCount >= fence.count,
                   trimmedLeading.dropFirst(runCount).allSatisfy(\.isWhitespace) {
                    activeFence = nil
                }
                continue
            }
            if let first = trimmedLeading.first, first == "`" || first == "~" {
                let runCount = trimmedLeading.prefix(while: { $0 == first }).count
                let rest = trimmedLeading.dropFirst(runCount)
                if runCount >= 3, !(first == "`" && rest.contains("`")) {
                    activeFence = (first, runCount)
                    continue
                }
            }
            if trimmedLeading.first == ">" { continue }
            kept.append(String(raw).trimmingCharacters(in: wrappingChars))
        }
        return kept
    }

    /// What follows `marker` at the start of `line`, trimmed of spaces and
    /// wrapping, cut to the longest kept (in Unicode scalars on Character
    /// boundaries); nil when the line does not start with it.
    private static func value(of line: String, after marker: String, limit: Int? = maximumLength) -> String? {
        guard line.hasPrefix(marker) else { return nil }
        let value = line.dropFirst(marker.count)
            .trimmingCharacters(in: wrappingChars)
        return limit.map { TaskPromptText.boundedPrefix(value, maxScalars: $0) } ?? value
    }
}
