import Foundation
import LeverageKit
import SwiftUI

/// Keeps one view model for as long as the view lives, built the first time
/// the view's body needs it (the context is only in the environment then).
@MainActor
final class ScreenModelBox<Model> {
    private var model: Model?

    func model(make: () -> Model) -> Model {
        if let model { return model }
        let made = make()
        model = made
        return made
    }
}

/// The board: the screen of the Board tab (MA-1), with setup's checklist or
/// line above it while one applies. Built with no arguments; the shell puts
/// its `ScreenContext` in the environment.
struct BoardView: View {
    @Environment(ScreenContext.self) private var context
    var body: some View {
        let model = context.board
        VStack(alignment: .leading, spacing: 12) {
            // Setup's line or checklist, only while one applies.
            if SetupBoardHeader.showsChecklist(context.setup) || context.setup.sentTaskTitle != nil {
                SetupBoardHeader(setup: context.setup, cards: model.cards)
            }
            BoardContent(
                model: model, navigator: context.navigator, projects: context.paneProjects,
                open: { context.navigator.open(task: $0) })
        }
        .task {
            model.attach(to: context.feed)
            await model.load()
            while !Task.isCancelled {
                do { try await Task.sleep(for: SavedViewsModel.refreshEvery) } catch { return }
                await model.load()
            }
        }
        .task(id: context.navigator.savedViewID) {
            await context.savedViews.select(context.navigator.savedViewID)
        }
        .onChange(of: context.activeSavedView?.view, initial: true) { _, view in
            if let view { context.navigator.adopt(view) }
        }
        .onDisappear { model.detach() }
    }
}

/// The finished task's card and where it is shown: a lane and its place in
/// that lane, or a place in the list.
struct LitCardPlace: Hashable {
    let id: UUID
    let lane: BoardLane?
    let index: Int?
}

/// The board's filters, any read failure, and the lanes side by side.
struct BoardContent: View {
    @Bindable var model: BoardModel
    @Bindable var navigator: Navigator
    let projects: [Project]
    let open: (UUID) -> Void
    @Environment(ScreenContext.self) private var context: ScreenContext?
    @State private var isManagingLabels = false
    @State private var labelTask: TaskPageModel?
    @State private var viewDraft: ViewEditorDraft?

    /// The finished task's card, while the setup checklist shows.
    private var litCardID: UUID? {
        guard let setup = context?.setup, setup.presentation == .checklist else { return nil }
        return setup.facts.doneTask?.id
    }

    /// Where the finished task's card is: its lane and place on the board, or
    /// its row in the list. Setup can learn that the task is Done before the
    /// board moves its card to the Done lane, so the scroll to it follows the
    /// card's place as well as its ID.
    private var litCardPlace: LitCardPlace? {
        guard let id = litCardID else { return nil }
        if navigator.boardLayout == .list {
            return LitCardPlace(id: id, lane: nil, index: listGroups.flatMap(\.rows).firstIndex { $0.id.task == id })
        }
        let lane = lanes.first { $0.cards.contains { $0.id == id } }
        return LitCardPlace(id: id, lane: lane?.lane, index: lane?.cards.firstIndex { $0.id == id })
    }

    private var listGroups: [BoardListGroup] {
        guard navigator.boardLayout == .list else { return [] }
        return context?.boardListGroups ?? BoardListGroup.make(
            cards: model.matchingCards(navigator.boardFilter), grouping: navigator.boardGrouping,
            sorting: navigator.boardSorting, projects: projects)
    }

    private var lanes: [LaneContent] { context?.boardLanes ?? model.lanes(matching: navigator.boardFilter) }

    private var isSavedView: Bool { navigator.savedViewID != nil }

    private var visibleIDs: [UUID] {
        if navigator.boardLayout == .list { return listGroups.flatMap(\.rows).map(\.id.task) }
        return lanes.flatMap(\.cards).map(\.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            controls
            if navigator.boardLayout == .list { listControls }
            if model.state == .loading && !isSavedView {
                Text(BoardCopy.loading.text)
                    .font(.system(size: Tokens.FontSize.body))
                    .foregroundStyle(Tokens.Palette.text2)
            }
            viewContents
        }
        .sheet(item: $viewDraft, content: viewEditor)
        .sheet(isPresented: $isManagingLabels, content: labelsManager)
        .sheet(isPresented: Binding(get: { labelTask != nil }, set: { if !$0 { labelTask = nil } }),
               content: labelsEditor)
        .onChange(of: listGroups.flatMap(\.rows).map(\.id), initial: true) { _, ids in
            guard navigator.boardLayout == .list else { return }
            if let selected = navigator.selectedListRowID, ids.contains(selected),
               selected.task == navigator.selectedBoardTaskID { return }
            if let task = navigator.selectedBoardTaskID {
                navigator.selectListRow(ids.first { $0.task == task })
            }
        }
        .onChange(of: visibleIDs, initial: true) { _, ids in
            if let selected = navigator.selectedBoardTaskID, !ids.contains(selected) {
                navigator.selectListRow(nil)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            if let line = notice {
                Text(line.text)
                    .font(.system(size: Tokens.FontSize.body, weight: .medium))
                    .foregroundStyle(Tokens.Tone.stop.foreground)
            }
            if !isSavedView {
                if navigator.boardFilter.options.projectIDs.count <= 1 { projectPicker }
                if navigator.boardFilter.options.agentIDs.count <= 1 { agentPicker }
            }
            Spacer(minLength: 0)
            layoutPicker
            if !isSavedView, navigator.boardFilter.options.states.isEmpty {
                Toggle(BoardCopy.showCancelled.text, isOn: $model.showCancelled)
                    .toggleStyle(.checkbox)
                    .font(.system(size: Tokens.FontSize.small))
            }
            if context != nil { boardMenu }
        }
    }

    private var boardMenu: some View {
        Menu(SavedViewsCopy.views.text) {
            if let view = context?.activeSavedView?.view {
                Button(SavedViewsCopy.editView.text) {
                    viewDraft = ViewEditorDraft(target: .existing(view), filters: view.filters, layout: navigator.boardLayout,
                                               grouping: navigator.boardGrouping, sorting: navigator.boardSorting)
                }
            } else if !isSavedView {
                Button(SavedViewsCopy.filters.text) {
                    viewDraft = ViewEditorDraft(target: .filters, filters: navigator.boardFilter.options,
                                               layout: navigator.boardLayout, grouping: navigator.boardGrouping,
                                               sorting: navigator.boardSorting)
                }
                Button(SavedViewsCopy.saveView.text) {
                    let position = (context?.savedViews.views.map(\.view.position).max() ?? -1) + 1
                    viewDraft = draft(.new(position: position))
                }
            }
            Button(WorkspaceLabelCopy.manage.text) { isManagingLabels = true }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private var viewContents: some View {
        if isSavedView, let failure = context?.savedViews.selectionFailure {
            VStack(alignment: .leading) {
                Text(failure.text).foregroundStyle(Tokens.Tone.stop.foreground)
                Button(ShellCopy.tryAgain.text) { Task { await context?.savedViews.refresh() } }
            }
        }
        if isSavedView, let view = context?.activeSavedView, !view.missingLabelIDs.isEmpty {
            Text(SavedViewsCopy.missingLabel.text).foregroundStyle(Tokens.Tone.wait.foreground)
        } else if isSavedView, context?.activeSavedRead == nil {
            if context?.savedViews.selectionFailure == nil { ProgressView(SavedViewsCopy.loading.text) }
        } else {
            scrollingCards
        }
    }

    private func draft(_ target: ViewEditorDraft.Target) -> ViewEditorDraft {
        .init(target: target, filters: navigator.boardFilter.saved(showCancelled: model.showCancelled),
              layout: navigator.boardLayout, grouping: navigator.boardGrouping, sorting: navigator.boardSorting)
    }

    @ViewBuilder private func viewEditor(_ draft: ViewEditorDraft) -> some View {
        if let context {
            SavedViewEditor(draft: draft, projects: projects, agents: model.agents,
                            labels: context.workspaceLabels, model: context.savedViews,
                            applyFilters: { navigator.boardFilter.options = $0 },
                            openSavedView: navigator.selectSavedView, dismiss: { viewDraft = nil })
        }
    }

    private var scrollingCards: some View {
        ScrollViewReader { reader in
            ScrollView([.horizontal, .vertical]) { cards }
                .spotlightAnchor(.boardLanes)
                .task(id: litCardPlace) {
                    guard let id = litCardID else { return }
                    if navigator.boardLayout == .list {
                        if let row = listGroups.flatMap(\.rows).first(where: { $0.id.task == id }) {
                            reader.scrollTo(row.id, anchor: .center)
                        }
                    } else {
                        reader.scrollTo(id, anchor: .center)
                    }
                }
                .onChange(of: navigator.selectedBoardTaskID) { _, id in
                    if let id, navigator.boardLayout == .board { reader.scrollTo(id) }
                }
                .onChange(of: navigator.selectedListRowID) { _, id in
                    if let id, navigator.boardLayout == .list { reader.scrollTo(id) }
                }
        }
    }

    @ViewBuilder private var cards: some View {
        if navigator.boardLayout == .list {
            BoardListRows(groups: listGroups, projects: projects, asOf: context?.activeSavedRead?.asOf ?? model.asOf,
                          selected: navigator.selectedListRowID, select: navigator.selectListRow, open: open,
                          setLabels: { id in beginSettingLabels(id) })
        } else {
            BoardLanes(lanes: lanes,
                       open: open, selected: navigator.selectedBoardTaskID)
                .padding(.bottom, 8)
        }
    }

    @ViewBuilder private func labelsManager() -> some View {
        if let context {
            LabelManagerSheet(model: context.workspaceLabels, dismiss: { isManagingLabels = false })
        }
    }

    @ViewBuilder private func labelsEditor() -> some View {
        if let context, let labelTask {
            TaskLabelsSheet(task: labelTask, labels: context.workspaceLabels, dismiss: { self.labelTask = nil },
                            onSave: { await model.load() })
        }
    }

    private var layoutPicker: some View {
        Picker(BoardListCopy.layout.text, selection: $navigator.boardLayout) {
            ForEach(ViewLayout.allCases, id: \.self) { layout in
                Text(BoardListCopy.layout(layout)).tag(layout)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 120)
    }

    private func beginSettingLabels(_ id: UUID) {
        labelTask = context?.taskPageModel(for: id)
    }

    private var listControls: some View {
        HStack {
            Picker(BoardListCopy.grouping.text, selection: $navigator.boardGrouping) {
                ForEach(ViewGrouping.allCases, id: \.self) { grouping in
                    Text(BoardListCopy.grouping(grouping)).tag(grouping)
                }
            }
            Picker(BoardListCopy.sorting.text, selection: $navigator.boardSorting) {
                ForEach(ViewSorting.allCases, id: \.self) { sorting in
                    Text(BoardListCopy.sorting(sorting)).tag(sorting)
                }
            }
            if context != nil, let id = navigator.selectedBoardTaskID {
                Button(WorkspaceLabelCopy.setLabels.text) { beginSettingLabels(id) }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var projectPicker: some View {
        Picker(BoardCopy.projectFilter.text, selection: $navigator.boardFilter.projectID) {
            Text(ShellCopy.allProjects.text).tag(nil as UUID?)
            ForEach(projects, id: \.id) { project in
                Text(verbatim: ProjectsCopy.projectName(project))
                    .tag(Optional(project.id))
            }
            if let selected = navigator.boardFilter.projectID, !projects.contains(where: { $0.id == selected }) {
                Text(BoardCopy.selectedProject.text).tag(Optional(selected))
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(maxWidth: 190)
    }

    private var agentPicker: some View {
        Picker(BoardCopy.agentFilter.text, selection: $navigator.boardFilter.agentID) {
            Text(BoardCopy.allAgents.text).tag(nil as UUID?)
            ForEach(model.agents, id: \.id) { agent in
                Text(verbatim: agent.name).tag(Optional(agent.id))
            }
            if let selected = navigator.boardFilter.agentID, !model.agents.contains(where: { $0.id == selected }) {
                Text(BoardCopy.selectedAgent.text).tag(Optional(selected))
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(maxWidth: 190)
    }

    private var notice: ShellCopy? {
        switch model.state {
        case .failed(let copy): copy
        case .signedOut: ShellCopy.transportUnauthenticated
        case .loading, .loaded: nil
        }
    }
}

/// The lanes side by side.
struct BoardLanes: View {
    let lanes: [LaneContent]
    let open: (UUID) -> Void
    var selected: UUID? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(lanes) { lane in
                LaneView(content: lane, open: open, selected: selected)
            }
        }
    }
}

/// One lane: its heading and count, then its cards or a dashed empty box.
struct LaneView: View {
    let content: LaneContent
    let open: (UUID) -> Void
    var selected: UUID? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(content.lane.heading.text)
                    .font(.system(size: Tokens.FontSize.body, weight: .semibold))
                Text(verbatim: String(content.count))
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
            }
            .accessibilityElement(children: .combine)
            VStack(spacing: 8) {
                if content.cards.isEmpty {
                    Text(BoardCopy.emptyLane.text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                        .frame(maxWidth: .infinity, minHeight: 56)
                        .overlay(
                            RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
                                .strokeBorder(Tokens.Palette.line, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                } else {
                    ForEach(content.cards) { card in
                        TaskCard(card: card, open: open, isSelected: card.id == selected)
                            .id(card.id)
                    }
                }
            }
        }
        .frame(width: 208)
    }
}
