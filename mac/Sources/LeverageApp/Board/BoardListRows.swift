import LeverageKit
import SwiftUI

struct BoardListRows: View {
    let groups: [BoardListGroup]
    let projects: [Project]
    let asOf: Date?
    let expansion: TaskRowExpansion
    @Environment(\.themeLayout) private var layout
    @FocusState private var focused: BoardListGroup.Row.ID?
    let selected: BoardListGroup.Row.ID?
    let select: (BoardListGroup.Row.ID) -> Void
    let open: (UUID) -> Void
    var setLabels: ((UUID) -> Void)? = nil
    /// The finished task's row, whose title cell setup's spotlight lights.
    var litRow: BoardListGroup.Row.ID? = nil

    private enum Column: CGFloat {
        case priority = 62
        case task = 230
        case project = 118
        case labels = 152
        case agent = 102
        case time = 104
        case spend = 88
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            header
            if groups.isEmpty {
                Text(BoardListCopy.noTasks.text)
                    .foregroundStyle(Tokens.Palette.text2).padding(.vertical, 16)
            }
            ForEach(groups) { group in
                if group.id != .all {
                    HStack(spacing: 8) {
                        Text(verbatim: group.title).font(.headline)
                        Text(group.rows.count, format: .number).foregroundStyle(Tokens.Palette.text2)
                    }
                    .font(.callout)
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                }
                ForEach(group.rows) { row in
                    VStack(alignment: .leading, spacing: 0) {
                        let preview = layout.expandableRows ? expansion.preview(for: row.id) : nil
                        taskRow(row, expanded: preview != nil)
                        if let preview {
                            ExpandedTaskDetail(model: preview, card: row.card, open: { openTask(row.id) })
                                .id(row.card.lastChangedAt)
                        }
                        Divider()
                    }
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .onChange(of: selected, initial: true) { _, id in
            if layout.expandableRows { focused = id }
        }
        .onChange(of: focused) { _, id in
            // The window handles Return using the selection, including after Tab.
            if layout.expandableRows, let id, id != selected { select(id) }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            column(Column.priority) { Text(BoardListCopy.priority.text) }
            column(Column.task) { Text(BoardListCopy.title.text) }
            column(Column.project) { Text(BoardCopy.projectFilter.text) }
            column(Column.labels) { Text(BoardListCopy.labels.text) }
            column(Column.agent) { Text(BoardCopy.agentFilter.text) }
            column(Column.time) { Text(BoardListCopy.timeInState.text) }
            column(Column.spend, alignment: .trailing) { Text(BoardListCopy.spend.text) }
        }
        .font(.caption.bold()).foregroundStyle(Tokens.Palette.text2)
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
        .accessibilityAddTraits(.isHeader)
    }

    private func openTask(_ id: BoardListGroup.Row.ID) {
        select(id)
        open(id.task)
    }

    private func taskRow(_ row: BoardListGroup.Row, expanded: Bool) -> some View {
        let card = row.card
        let project = projects.first { $0.id == card.projectID }
        let disclosure: BoardListCopy = expanded ? .collapse : .expand
        func changeExpansion(_ show: Bool) {
            select(row.id)
            focused = row.id
            expansion.setExpanded(show, for: row.id)
        }
        return Button {
            if layout.expandableRows {
                changeExpansion(!expanded)
            } else {
                select(row.id)
            }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                column(.priority) {
                    HStack(spacing: 8) {
                        if layout.expandableRows {
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.callout.bold()).frame(width: 16)
                                .accessibilityHidden(true)
                        }
                        PriorityBars(priority: card.priority)
                    }
                }
                column(.task) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: card.title).font(.body.weight(.medium))
                        Chip(text: AnalyticsCopy.state(card.state).text, tone: card.chip?.tone ?? .plain)
                        if let waiting = card.waitingLine {
                            Text(verbatim: waiting).font(.caption).foregroundStyle(Tokens.Tone.wait.foreground)
                        }
                        ForEach(Array(card.tagLines.enumerated()), id: \.offset) { _, tag in
                            Text(verbatim: tag).font(.caption)
                        }
                    }
                }
                .spotlightAnchor(litRow == row.id ? .doneTask : nil)
                column(.project) {
                    Text(verbatim: project.map(ProjectsCopy.projectName) ?? BoardListCopy.noProject.text)
                }
                column(.labels) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(card.labels) { LabelPill(label: $0) }
                    }
                }
                column(.agent) {
                    Text(verbatim: card.agentName ?? (card.agentID == nil ? BoardListCopy.noAgent.text : BoardCopy.anAgent.text))
                }
                column(.time) {
                    Text(verbatim: asOf.map(card.timeInState) ?? BoardListCopy.unknownTime.text)
                        .monospacedDigit()
                }
                column(.spend, alignment: .trailing) {
                    Text(card.spent, format: .currency(code: "USD")).monospacedDigit()
                }
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, layout.expandableRows && layout.compactRows ? 4 : 8)
            .contentShape(Rectangle())
            .background(selected == row.id ? Tokens.Palette.primary.opacity(0.12) : Color.clear)
        }
        .buttonStyle(.plain)
        .focusable(interactions: layout.expandableRows ? .automatic : .activate)
        .focused($focused, equals: row.id)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .space], phases: .down) { press in
            // Hardware arrow keys also carry the function and numeric-pad flags.
            guard layout.expandableRows,
                  press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return .ignored }
            changeExpansion(press.key == .space ? !expanded : press.key == .rightArrow)
            return .handled
        }
        .id(row.id)
        .simultaneousGesture(TapGesture(count: 2).onEnded { openTask(row.id) })
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected == row.id ? .isSelected : [])
        .accessibilityActions {
            if layout.expandableRows {
                Button(disclosure.text) { changeExpansion(!expanded) }
            }
        }
        .accessibilityAction(named: BoardListCopy.openTask.text) { openTask(row.id) }
        .contextMenu {
            if layout.expandableRows {
                Button(disclosure.text) { changeExpansion(!expanded) }
            }
            Button(BoardListCopy.openTask.text) { openTask(row.id) }
            if let setLabels {
                Button(WorkspaceLabelCopy.setLabels.text) { setLabels(card.id) }
            }
        }
    }

    private func column<Content: View>(
        _ column: Column, alignment: Alignment = .leading, @ViewBuilder content: () -> Content
    ) -> some View {
        content().multilineTextAlignment(alignment == .trailing ? .trailing : .leading)
            .frame(width: column.rawValue, alignment: alignment)
    }
}
