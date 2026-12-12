import LeverageKit
import SwiftUI

/// The board survives a visit to the task page. Keep just one preview on
/// that board, keyed by group as well as task so label groups stay independent.
@MainActor
@Observable
final class TaskRowExpansion {
    typealias ID = BoardListGroup.Row.ID

    private var expanded: (id: ID, model: TaskPageModel)?
    private let api: any OwnerAPI
    private let noteRead: @MainActor (Int) -> Void

    init(api: any OwnerAPI, noteRead: @escaping @MainActor (Int) -> Void) {
        self.api = api
        self.noteRead = noteRead
    }

    func preview(for id: ID) -> TaskPageModel? {
        expanded?.id == id ? expanded?.model : nil
    }

    func setExpanded(_ show: Bool, for id: ID) {
        if show {
            guard expanded?.id != id else { return }
            expanded = (id, TaskPageModel(taskID: id.task, api: api, noteRead: noteRead))
        } else if expanded?.id == id {
            collapse()
        }
    }

    func reconcile(visible: [ID]) {
        if let expanded, !visible.contains(expanded.id) { collapse() }
    }

    func collapse() { expanded = nil }
}

/// A read-only excerpt of the task page. The list already shows the task's
/// title, priority, state, tags, project, labels, agent, time and spend.
struct ExpandedTaskDetail: View {
    let model: TaskPageModel
    let card: BoardCard
    let open: () -> Void
    // A trip to the task page can delete content. The preview model survives,
    // but its old read must not show on a new visit or a new card revision.
    @State private var didRead = false
    @Environment(\.themeLayout) private var layout
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(TaskPageCopy.sectionDetails.text).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(BoardListCopy.openTask.text, action: open)
            }
            switch didRead ? model.state : .loading {
            case .loading: ProgressView(TaskPageCopy.loading.text).controlSize(.small)
            case .loaded:
                if model.isContentDeleted {
                    Text(TaskPageCopy.contentDeleted.text)
                } else {
                    contents
                }
            case .failed(let reason):
                Text(reason.text).foregroundStyle(Tokens.Tone.stop.foreground)
                Button(ShellCopy.tryAgain.text) { Task { await model.load() } }
            case .notFound: Text(TaskPageCopy.noTask.text)
            case .signedOut: Text(ShellCopy.transportUnauthenticated.text)
            }
        }
        .font(.body)
        .foregroundStyle(Tokens.Palette.text)
        .padding(layout.compactRows ? 10 : 14)
        .frame(width: 472, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(layout.solidRows || reduceTransparency ? Tokens.Palette.flatSurface : Tokens.Palette.surface, in: shape)
        .overlay(shape.strokeBorder(Tokens.Palette.line))
        .padding(.leading, 38)
        .padding(.bottom, layout.compactRows ? 6 : 10)
        .task {
            await model.load()
            if !Task.isCancelled { didRead = true }
        }
        .onDisappear { didRead = false }
    }

    @ViewBuilder private var contents: some View {
        Text(verbatim: card.statusLine).font(.callout.weight(.medium))
        if let note = card.note { Text(verbatim: note).foregroundStyle(Tokens.Palette.text2) }
        if let details = model.details { Text(verbatim: details).textSelection(.enabled) }
        let criteria = model.criteria
        if !criteria.isEmpty {
            Divider()
            Text(TaskPageCopy.sectionCriteria.text).font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(criteria) { criterion in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: criterion.isDone ? "checkmark.circle.fill" : "circle")
                        .accessibilityHidden(true)
                    Text(verbatim: criterion.text)
                    Spacer(minLength: 8)
                    Text(verbatim: criterion.stateText).font(.callout).foregroundStyle(Tokens.Palette.text2)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}
