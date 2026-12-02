import Foundation
import LeverageKit

enum TaskTagCopy {
    static let tags = "Tags"
    static let add = "Add tag"
    static let remove = "Remove tag"
    static let change = "Change tag kind"
    static let resolve = "Resolve tag"
    static let kind = "Kind"
    static let statement = "Statement"
    static let task = "Task"
    static let target = "What does this tag name?"
    static let search = "Find a task by title"
    static let empty = "No matching tasks"
    static let searchFailed = "Couldn’t search tasks. Try again."
    static let blocked = "Blocked"
    static let warning = "Warning"
    static let close = "Close"
    static func relatedTitle(_ title: String, state: TaskState) -> String { "\(title) · \(AnalyticsCopy.state(state).text)" }
    static func changeLabel(_ label: String, from kind: TagKind) -> String {
        "\(label) → \(kind == .blocked ? warning : blocked)"
    }

    static func name(_ kind: TagKind) -> String { kind == .blocked ? blocked : warning }
    static func label(kind: TagKind, title: String?, statement: String?) -> String {
        if let title { return kind == .blocked ? "Blocked by \(title)" : "Depends on \(title)" }
        return kind == .blocked ? "Blocked by \(statement ?? "Deleted")" : "Warning: \(statement ?? "Deleted")"
    }
    static func inverse(_ entry: OwnerTaskTag) -> String {
        entry.tag.kind == .blocked ? "Blocks \(entry.sourceTask.title)" : "Affects \(entry.sourceTask.title)"
    }
    static func unblocking(_ name: String) -> String { "\(name) is unblocking" }
    static func offer(_ names: String) -> String { "Offer it to \(names) again" }
    static func history(_ tag: TaskTag) -> String? {
        switch tag.resolutionSource {
        case .holder: return "Resolved by the agent" + (tag.resolutionEvidence.map { " · \($0.value)" } ?? "")
        case .owner: return "Resolved by you"
        case .namedTaskDone: return "Resolved when the related task reached Done"
        case nil: return tag.downgradeReason
        }
    }
}
