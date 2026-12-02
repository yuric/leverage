import Foundation
import LeverageKit

/// Names and options in the readable export come from the same snapshot as its tasks.
struct DirectingExportMarkdown {
    private let taskNames: [String: String]
    private let projectNames: [String: String]
    private let agentNames: [String: String]
    private let labelNames: [String: String]

    init(_ export: WorkspaceExport) {
        taskNames = Dictionary(uniqueKeysWithValues: export.tasks.map { ($0.id.lowercased(), $0.title) })
        projectNames = Dictionary(uniqueKeysWithValues: export.projects.map { ($0.id.lowercased(), $0.name) })
        labelNames = Dictionary(uniqueKeysWithValues: (export.labels ?? []).map { ($0.id.contractString, $0.name) })
        agentNames = Dictionary((export.chat ?? []).compactMap { message in
            message.authorSeatID.map { ($0.lowercased(), message.authorName) }
        }, uniquingKeysWith: { _, newest in newest })
    }

    func taskFacts(_ task: ExportTask) -> [String] {
        var facts: [String] = []
        if let agent = task.delegateSeatID {
            facts.append("\(ExportCopy.delegate.text): \(task.delegateName ?? agent)")
        }
        if let ids = task.labelIDs, !ids.isEmpty {
            facts.append("\(ExportCopy.labels.text): " + ids.map { labelNames[$0.lowercased()] ?? $0 }.joined(separator: ", "))
        }
        return facts
    }

    func tags(_ task: ExportTask) -> [String] {
        (task.tags ?? []).map { tag in
            let subject = tag.statement ?? tag.targetTaskID.map { taskNames[$0.lowercased()] ?? ExportCopy.deletedTask.text } ?? ""
            var line = "- \(words(tag.kind)): \(subject) (\(words(tag.state)))"
            if let evidence = tag.resolutionEvidence { line += "\n  - \(words(evidence.kind)): \(evidence.value)" }
            if let reason = tag.downgradeReason { line += "\n  - \(ExportCopy.reason.text): \(reason)" }
            return line
        }
    }

    func workspaceSections(_ export: WorkspaceExport) -> [String] {
        var sections: [String] = []
        if let labels = export.labels, !labels.isEmpty {
            sections += ["## " + ExportCopy.labels.text, labels.map { "- \($0.name) (\(words($0.colour.rawValue)))" }.joined(separator: "\n")]
        }
        if let views = export.views, !views.isEmpty {
            sections.append("## " + ExportCopy.views.text)
            for entry in views {
                let view = entry.view
                sections.append("### " + view.name)
                let settings = [(ExportCopy.layout, words(view.layout.rawValue)), (.grouping, words(view.grouping.rawValue)),
                                (.sorting, words(view.sorting.rawValue))]
                sections.append((settings + filters(entry)).map { "- \($0.0.text): \($0.1)" }.joined(separator: "\n"))
            }
        }
        if let chat = export.chat, !chat.isEmpty {
            sections.append("## " + ExportCopy.chat.text)
            sections += chat.map { message in
                let task = message.taskID.map { " — " + (taskNames[$0.lowercased()] ?? ExportCopy.deletedTask.text) } ?? ""
                return "- \(message.authorName), \(message.createdAt)\(task): \(message.text)"
            }
        }
        return sections
    }

    private func filters(_ export: ExportSavedView) -> [(ExportCopy, String)] {
        let filters = export.view.filters
        let viewNames = Dictionary((export.filterAgents ?? []).map { ($0.id.lowercased(), $0.name) },
                                   uniquingKeysWith: { first, _ in first })
        let missingLabels = Set(export.missingLabelIDs ?? [])
        func agent(_ id: UUID) -> String {
            viewNames[id.contractString] ?? agentNames[id.contractString] ?? id.contractString
        }
        let fields: [(ExportCopy, [String])] = [
            (.projects, filters.projectIDs.map { projectNames[$0.contractString] ?? $0.contractString }),
            (.agents, filters.agentIDs.map(agent)),
            (.delegate, filters.delegateSeatIDs.map { $0.map(agent) ?? ExportCopy.noDelegate.text }),
            (.states, filters.states.map { words($0.rawValue) }),
            (.labels, filters.labelIDs.filter { !missingLabels.contains($0) }.map { labelNames[$0.contractString] ?? $0.contractString }),
            (.removedLabels, (export.missingLabelIDs ?? []).map(\.contractString)),
            (.priority, filters.priorities.map { words($0.rawValue) }),
        ]
        var result = fields.compactMap { key, values in values.isEmpty ? nil : (key, values.joined(separator: ", ")) }
        if let value = filters.waitingOnYou { result.append((.waitingOnYou, value ? ExportCopy.yes.text : ExportCopy.no.text)) }
        if let value = filters.hasOpenBlockedTag { result.append((.blocked, value ? ExportCopy.yes.text : ExportCopy.no.text)) }
        if let hours = filters.minimumHoursInState { result.append((.hoursInState, hours.formatted())) }
        return result
    }

    private func words(_ value: String) -> String { WorkspaceExportMarkdown.words(value) }
}
