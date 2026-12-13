import Foundation
import LeverageKit

/// Only criterion and blocker builds construct this context (FR-216 to FR-218).
struct ProjectChecks: Sendable {
    let commands: [String]
    let hash: String
    let title: String
    let subject: String
    let blocker: Bool

    init?(_ briefing: Briefing, subject: String?, blocker: Bool = false) {
        guard briefing.buildCommandsEnabled, let subject else { return nil }
        commands = Self.validated(briefing.buildCommands)
        hash = briefing.hash
        title = briefing.contract.title
        self.subject = subject
        self.blocker = blocker
    }

    static func verified(_ harness: LeverageKit.Harness, _ version: String?) -> Bool {
        guard let expected = ProjectCommandRules.verifiedVersions[harness], let version else { return false }
        switch harness {
        case .claudeCode: return version == "\(expected) (Claude Code)"
        case .codex: return version == "codex-cli \(expected)"
        default: return false
        }
    }

    static func validated(_ entries: [String]) -> [String] {
        typealias Rules = ProjectCommandRules
        guard entries.count <= Rules.maximumEntries else { return [] }
        for entry in entries {
            guard entry.utf8.count <= Rules.maximumLength,
                  entry.range(of: Rules.entryPattern, options: .regularExpression) != nil else { return [] }
            let words = entry.split(separator: " ")
            let program = words[0].lowercased().replacingOccurrences(
                of: Rules.versionSuffixPattern, with: "", options: .regularExpression)
            guard !Rules.refusedPrograms.contains(program) else { return [] }
            if let subcommands = Rules.allowedSubcommands[program] {
                guard words.count > 1, subcommands.contains(String(words[1])) else { return [] }
            }
        }
        return entries
    }

    static func instructions(_ commands: [String]) -> String {
        let list = commands.isEmpty ? "No project checks were granted for this run." :
            "Run these owner-approved project checks before reporting evidence:\n" + commands.joined(separator: "\n")
        return """
            \(list)
            Work only in this folder. Leave changes for the owner. Do not stage, commit, fetch, merge or push.
            If a check fails or cannot run, say so. Never claim a check you did not run.

            """
    }

    /// Read command records, never strings from assistant messages or stdout.
    static func results(_ commands: [String], trace: HarnessTranscript?, redaction: TranscriptRedaction)
        -> [ReadyToCommit.Check] {
        commands.map { entry in
            let shown = trace?.commands.last { $0.line == entry || $0.line.hasPrefix(entry + " ") }
            let line = shown.map { redaction.apply($0.line) }
            // A compound command reports the shell's status, not necessarily the check's.
            let simple = shown?.line.range(of: ProjectCommandRules.entryPattern, options: .regularExpression) != nil
            return .init(command: redaction.apply(entry), line: line, exitStatus: simple ? shown?.exitStatus : nil)
        }
    }

    func note(taskID: UUID, changes: BuildSnapshot.Changes, evidence: String, trace: HarnessTranscript?,
              redaction: TranscriptRedaction) -> String? {
        let cleanTitle = redaction.redactOutbound(title, maxScalars: 160)
        let cleanSubject = redaction.redactOutbound(subject, maxScalars: 240)
        let message = [cleanTitle, cleanSubject].map { text in
            text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
                .map(String.init).joined()
        }.joined(separator: "\n\n") + "\nTask " + taskID.contractString
        let proof = redaction.redactOutbound(evidence, maxScalars: 800)
        let checks = Self.results(commands, trace: trace, redaction: redaction)
        let count = changes.added.count + changes.changed.count + changes.removed.count
        // Bound JSON after escaping. Never let the transcript cut a partial path or JSON object.
        var limit = min(200, count)
        var compact = false
        while true {
            var room = limit
            func paths(_ names: [String]) -> [String] {
                let kept = names.prefix(room)
                room -= kept.count
                return kept.map { redaction.apply($0) }
            }
            var reasons = changes.incomplete
            if count > limit { reasons.append("Showing \(limit) of \(count) changed paths.") }
            if compact { reasons.append("Some check details or evidence exceeded the transcript limit.") }
            let summary = ReadyToCommit(
                added: paths(changes.added), changed: paths(changes.changed), removed: paths(changes.removed),
                incomplete: reasons, checks: compact ? checks.map { .init(command: $0.command, line: nil, exitStatus: nil) } : checks,
                evidence: compact ? [] : [proof], message: message)
            if let note = summary.note(), note.unicodeScalars.count <= TranscriptEntry.maximumTextLength,
               ReadyToCommit.parse(redaction.apply(note)) != nil { return note }
            if limit > 0 { limit /= 2 }
            else if !compact { compact = true }
            else { return nil }
        }
    }
}
