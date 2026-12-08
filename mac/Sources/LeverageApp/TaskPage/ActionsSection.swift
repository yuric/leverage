import Foundation
import LeverageKit
import SwiftUI

struct TaskActionRow: Identifiable {
    let id: UUID
    let kind: String
    let description: String
    let state: String
    let approvedBy: String?
    /// The action's advisory condition, shown whenever it has one (FR-212).
    let condition: String?
    /// The agent that added the action (FR-211).
    let addedBy: String?
    /// The builder's own report that the condition held (FR-212).
    let builderReport: TaskActionReport?
}

/// The builder's report, a link when it is one the app can open.
struct TaskActionReport: Equatable {
    let value: String
    let url: URL?

    init(_ evidence: OutwardAction.StartEvidence) {
        value = evidence.value
        let candidate = evidence.kind == .link ? URL(string: evidence.value) : nil
        url = candidate.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
    }
}

struct ActionsSection: View {
    let rows: [TaskActionRow]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(TaskPageCopy.sectionActions.text)
                .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                .foregroundStyle(Tokens.Palette.text2)
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: row.kind)
                            .font(.system(size: Tokens.FontSize.body, weight: .semibold))
                        Spacer(minLength: 8)
                        Text(verbatim: row.state)
                            .font(.system(size: Tokens.FontSize.small))
                            .foregroundStyle(Tokens.Palette.text2)
                    }
                    Text(verbatim: row.description)
                        .font(.system(size: Tokens.FontSize.body))
                        .textSelection(.enabled)
                    if let condition = row.condition {
                        Text(TaskPageCopy.actionCondition.filled(["condition": condition]))
                            .font(.system(size: Tokens.FontSize.small))
                            .foregroundStyle(Tokens.Palette.text2)
                            .textSelection(.enabled)
                    }
                    if let name = row.addedBy {
                        Text(TaskPageCopy.actionAddedBy.filled(["name": name]))
                            .font(.system(size: Tokens.FontSize.small))
                            .foregroundStyle(Tokens.Palette.text2)
                    }
                    if let report = row.builderReport {
                        if let url = report.url {
                            HStack(spacing: 4) {
                                Text(TaskPageCopy.actionBuilderReport.filled(["value": ""]))
                                Link(report.value, destination: url)
                            }
                            .font(.system(size: Tokens.FontSize.small))
                            .foregroundStyle(Tokens.Palette.text2)
                        } else {
                            Text(TaskPageCopy.actionBuilderReport.filled(["value": report.value]))
                                .font(.system(size: Tokens.FontSize.small))
                                .foregroundStyle(Tokens.Palette.text2)
                                .textSelection(.enabled)
                        }
                    }
                    if let name = row.approvedBy {
                        Text(TaskPageCopy.approvedBy.filled(["name": name]))
                            .font(.system(size: Tokens.FontSize.small))
                            .foregroundStyle(Tokens.Palette.text2)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.control))
            }
        }
    }
}
