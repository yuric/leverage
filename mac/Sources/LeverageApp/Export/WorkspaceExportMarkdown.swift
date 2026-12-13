import Foundation
import LeverageKit

/// A readable Markdown rendering of a `WorkspaceExport`. Task text is the
/// owner's own and is written as it is.
enum WorkspaceExportMarkdown {
    static func render(_ export: WorkspaceExport) -> String {
        var out: [String] = []
        out.append("# \(ExportCopy.fileTitle.text)")
        out.append("\(ExportCopy.fileExportedAt.text): \(export.exportedAt)")
        out.append("## \(ExportCopy.keepPrivateHeading.text)")
        out.append(ExportCopy.keepPrivate.text)
        var leftOut: [String] = []
        if export.deletedProjects > 0 { leftOut.append("- \(ExportCopy.leftOutProjects.text): \(export.deletedProjects)") }
        if export.deletedTasks > 0 { leftOut.append("- \(ExportCopy.leftOutTasks.text): \(export.deletedTasks)") }
        if !leftOut.isEmpty { out.append(leftOut.joined(separator: "\n")) }

        let directing = DirectingExportMarkdown(export)
        let projectIDs = Set(export.projects.map(\.id))
        for project in export.projects {
            out.append("## Project: \(project.name)")
            if !project.goal.isEmpty { out.append("Goal: \(project.goal)") }
            if !project.brief.isEmpty {
                out.append(project.brief.map { "- \(words($0.kind)): \($0.text)" }.joined(separator: "\n"))
            }
            if let commands = project.buildCommands, !commands.isEmpty {
                out.append("### " + ProjectsCopy.buildCommands.text)
                out.append(commands.map { "- `\($0)`" }.joined(separator: "\n"))
            }
            for task in export.tasks where task.projectID == project.id {
                out.append(contentsOf: render(task, level: 3, directing: directing))
            }
        }
        let loose = export.tasks.filter { $0.projectID.map { !projectIDs.contains($0) } ?? true }
        if !loose.isEmpty {
            out.append("## Tasks with no project")
            for task in loose { out.append(contentsOf: render(task, level: 3, directing: directing)) }
        }
        out.append(contentsOf: directing.workspaceSections(export))
        return out.joined(separator: "\n\n") + "\n"
    }

    private static func render(_ task: ExportTask, level: Int, directing: DirectingExportMarkdown) -> [String] {
        let hashes = String(repeating: "#", count: level)
        let sub = String(repeating: "#", count: level + 1)
        var out: [String] = ["\(hashes) \(task.title)"]
        var facts = ["State: \(words(task.state))", "Priority: \(words(task.priority))"]
        facts.append(contentsOf: directing.taskFacts(task))
        if let reference = task.workReference, !reference.isEmpty { facts.append("Work is in: \(reference)") }
        facts.append("Created: \(task.createdAt)")
        facts.append("Last changed: \(task.updatedAt)")
        out.append(facts.map { "- \($0)" }.joined(separator: "\n"))
        if !task.details.isEmpty { out.append(task.details) }

        let tagLines = directing.tags(task)
        if !tagLines.isEmpty {
            out.append("\(sub) \(ExportCopy.tags.text)")
            out.append(tagLines.joined(separator: "\n"))
        }
        if !task.criteria.isEmpty {
            out.append("\(sub) Criteria")
            out.append(task.criteria.map { criterion in
                var line = "- [\(criterion.state == "passed" ? "x" : " ")] \(criterion.text)"
                if criterion.state != "passed" { line += " (\(words(criterion.state)))" }
                if let at = criterion.passedAt { line += " (passed \(at))" }
                for item in criterion.evidence { line += "\n    - Evidence, \(words(item.kind)): \(item.value)" }
                return line
            }.joined(separator: "\n"))
        }
        if !task.actions.isEmpty {
            out.append("\(sub) Outward actions")
            out.append(task.actions.map { action in
                var lines = ["- \(words(action.kind)): \(action.description) (\(words(action.state)))"]
                if let address = action.appAddress { lines.append("    - App address: \(address)") }
                if let grant = action.grantID { lines.append("    - Push grant: \(grant)") }
                return lines.joined(separator: "\n")
            }.joined(separator: "\n"))
        }
        if !task.questions.isEmpty {
            out.append("\(sub) Questions and answers")
            out.append(task.questions.map { q in
                var lines = ["- Question from \(q.askedBy), \(q.askedAt): \(q.text)"]
                if let assumption = q.assumption { lines.append("    - Assumed: \(assumption)") }
                lines.append(q.answer.map { "    - Answer\(q.answeredAt.map { ", \($0)" } ?? ""): \($0)" }
                    ?? "    - \(words(q.outcome))")
                return lines.joined(separator: "\n")
            }.joined(separator: "\n"))
        }
        if !task.comments.isEmpty {
            out.append("\(sub) Comments")
            out.append(task.comments.map { "- \($0.author), \($0.createdAt): \($0.text)" }.joined(separator: "\n"))
        }
        if !task.reviews.isEmpty {
            out.append("\(sub) Reviews")
            out.append(task.reviews.map { review in
                var lines = ["- Review \(review.round), \(review.createdAt)"]
                if let note = review.handoffNote { lines.append("    - Handoff note: \(note)") }
                if let who = review.reviewer { lines.append("    - Reviewer: \(who)") }
                if let verdict = review.verdict { lines.append("    - Verdict: \(words(verdict))") }
                if let notes = review.notes { lines.append("    - Notes: \(notes)") }
                return lines.joined(separator: "\n")
            }.joined(separator: "\n"))
        }
        for note in task.commitSummaries ?? [] {
            guard let summary = ReadyToCommit.parse(note) else { continue }
            out.append("\(sub) \(RunTranscriptCopy.readyToCommit.text)")
            out.append(render(CommitSummaryDisplay(summary)))
        }
        if !task.timeline.isEmpty {
            out.append("\(sub) Timeline")
            out.append(task.timeline.map { "- \($0.at): \(words($0.type)) (\($0.actor))" }.joined(separator: "\n"))
        }
        return out
    }

    /// Keep untrusted names and text inside an indented code block, even
    /// if a build supplied Markdown fences or embedded line breaks.
    private static func render(_ summary: CommitSummaryDisplay) -> String {
        var lines = [RunTranscriptCopy.filesNotice.text]
        if !summary.incomplete.isEmpty {
            lines += [RunTranscriptCopy.incomplete.text, summary.incomplete]
        }
        lines.append(summary.files)
        if !summary.checks.isEmpty {
            lines += ["", RunTranscriptCopy.checksNotice.text, summary.checks]
        }
        lines += ["", RunTranscriptCopy.evidence.text, summary.evidence,
                  "", RunTranscriptCopy.suggestedMessage.text, summary.message]
        return lines.joined(separator: "\n").components(separatedBy: "\n")
            .map { "    " + ReadyToCommit.escapingControls($0) }
            .joined(separator: "\n")
    }

    /// `in_review` as "In review", `task.created` as "Task created".
    static func words(_ raw: String) -> String {
        let spaced = raw.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: ".", with: " ")
        return spaced.prefix(1).uppercased() + spaced.dropFirst()
    }
}
