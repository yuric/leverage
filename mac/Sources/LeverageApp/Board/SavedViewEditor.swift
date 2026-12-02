import LeverageKit
import SwiftUI

struct ViewEditorDraft: Identifiable {
    enum Target {
        case filters
        case new(position: Int)
        case existing(SavedView)
    }

    let id = UUID()
    let target: Target
    var name = ""
    var filters: ViewFilters
    var layout: ViewLayout
    var grouping: ViewGrouping
    var sorting: ViewSorting

    init(target: Target, filters: ViewFilters, layout: ViewLayout, grouping: ViewGrouping, sorting: ViewSorting) {
        self.target = target
        if case .existing(let view) = target { name = view.name }
        self.filters = filters
        self.layout = layout
        self.grouping = grouping
        self.sorting = sorting
    }

    init(view: SavedView) {
        self.init(target: .existing(view), filters: view.filters, layout: view.layout,
                  grouping: view.grouping, sorting: view.sorting)
    }

    var isFiltersOnly: Bool {
        if case .filters = target { true } else { false }
    }

    var title: SavedViewsCopy {
        switch target {
        case .filters: .filters
        case .new: .saveView
        case .existing: .editView
        }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var nameIsTooLong: Bool { trimmedName.unicodeScalars.count > SaveViewRequest.nameLimit }

    var filtersAreTooLarge: Bool {
        [filters.projectIDs.count, filters.agentIDs.count, filters.delegateSeatIDs.count, filters.labelIDs.count]
            .contains { $0 > SaveViewRequest.filterIDLimit }
    }

    var request: SaveViewRequest? {
        guard !trimmedName.isEmpty, !nameIsTooLong, !filtersAreTooLarge else { return nil }
        let viewID: UUID?
        let position: Int
        switch target {
        case .filters: return nil
        case .new(let newPosition): (viewID, position) = (nil, newPosition)
        case .existing(let view): (viewID, position) = (view.id, view.position)
        }
        return SaveViewRequest(id: viewID, name: trimmedName, position: position, filters: filters,
                               layout: layout, grouping: grouping, sorting: sorting)
    }
}

struct SavedViewEditor: View {
    @State var draft: ViewEditorDraft
    let projects: [Project]
    let agents: [Seat]
    let labels: WorkspaceLabelsModel
    let model: SavedViewsModel
    var applyFilters: (ViewFilters) -> Void = { _ in }
    var openSavedView: (UUID) -> Void = { _ in }
    let dismiss: () -> Void

    @State private var hours = ""
    @FocusState private var nameFocused: Bool

    private var hoursValue: Double? {
        try? FloatingPointFormatStyle<Double>(locale: .current).parseStrategy.parse(
            hours.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var allowsHours: Bool {
        hours.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hoursValue.map { $0.isFinite && $0 >= 0 } == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.title.text).font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !draft.isFiltersOnly {
                        TextField(SavedViewsCopy.name.text, text: $draft.name).focused($nameFocused)
                        if draft.nameIsTooLong {
                            Text(SavedViewsCopy.nameLimit.text).foregroundStyle(Tokens.Tone.stop.foreground)
                        }
                        presentation
                    }
                    ViewFilterFields(filters: $draft.filters, projects: projects, agents: agents, labels: labels)
                    if draft.filtersAreTooLarge {
                        Text(SavedViewsCopy.filterLimit.text).foregroundStyle(Tokens.Tone.stop.foreground)
                    }
                    TextField(SavedViewsCopy.minimumHours.text, text: $hours)
                    if !allowsHours {
                        Text(SavedViewsCopy.invalidHours.text).foregroundStyle(Tokens.Tone.stop.foreground)
                    }
                }
                .padding(.trailing, 4)
            }
            if let failure = model.writeFailure, !draft.isFiltersOnly {
                Text(failure.text).foregroundStyle(Tokens.Tone.stop.foreground)
            }
            HStack {
                Button(SavedViewsCopy.clearFilters.text) {
                    draft.filters = ViewFilters()
                    hours = ""
                }
                Spacer()
                Button(AddTaskCopy.cancel.text, action: dismiss).keyboardShortcut(.cancelAction)
                Button((draft.isFiltersOnly ? SavedViewsCopy.apply : .saveView).text, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!allowsHours || (!draft.isFiltersOnly && draft.request == nil))
            }
        }
        .padding(20)
        .frame(width: 476, height: 530)
        .disabled(model.isBusy)
        .interactiveDismissDisabled(model.isBusy)
        .task { await labels.load() }
        .onAppear {
            hours = draft.filters.minimumHoursInState.map { $0.formatted(.number) } ?? ""
            nameFocused = !draft.isFiltersOnly
        }
    }

    private var presentation: some View {
        VStack {
            Picker(BoardListCopy.layout.text, selection: $draft.layout) {
                ForEach(ViewLayout.allCases, id: \.self) { Text(BoardListCopy.layout($0)).tag($0) }
            }
            Picker(BoardListCopy.grouping.text, selection: $draft.grouping) {
                ForEach(ViewGrouping.allCases, id: \.self) { Text(BoardListCopy.grouping($0)).tag($0) }
            }
            Picker(BoardListCopy.sorting.text, selection: $draft.sorting) {
                ForEach(ViewSorting.allCases, id: \.self) { Text(BoardListCopy.sorting($0)).tag($0) }
            }
        }
    }

    private func submit() {
        guard allowsHours else { return }
        draft.filters.minimumHoursInState = hoursValue
        if draft.isFiltersOnly {
            applyFilters(draft.filters)
            dismiss()
        } else if let request = draft.request {
            Task {
                if let id = await model.save(request) {
                    dismiss()
                    openSavedView(id)
                }
            }
        }
    }
}

private struct ViewFilterFields: View {
    @Binding var filters: ViewFilters
    let projects: [Project]
    let agents: [Seat]
    let labels: WorkspaceLabelsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            choices(SavedViewsCopy.projectFilters.text, selection: $filters.projectIDs,
                    entries: projects.map { ($0.id, ProjectsCopy.projectName($0)) })
            choices(SavedViewsCopy.agentFilters.text, selection: $filters.agentIDs,
                    entries: agents.map { ($0.id, $0.name) })
            choices(SavedViewsCopy.delegates.text, selection: $filters.delegateSeatIDs,
                    entries: [(nil, SavedViewsCopy.noDelegate.text)] + agents.map { (Optional($0.id), $0.name) })
            choices(SavedViewsCopy.stateFilters.text, selection: $filters.states,
                    entries: TaskState.allCases.map { ($0, AnalyticsCopy.state($0).text) })
            choices(BoardListCopy.labels.text, selection: $filters.labelIDs, entries: labelEntries)
            if let failure = labels.readFailure {
                Text(failure.text).foregroundStyle(Tokens.Tone.stop.foreground)
                Button(ShellCopy.tryAgain.text) { Task { await labels.load() } }
            }
            choices(BoardListCopy.priority.text, selection: $filters.priorities,
                    entries: Priority.allCases.map { ($0, BoardListCopy.priority($0)) })
            boolean(SavedViewsCopy.waitingOnYou.text, selection: $filters.waitingOnYou)
            boolean(SavedViewsCopy.openBlockedTag.text, selection: $filters.hasOpenBlockedTag)
        }
    }

    private var labelEntries: [(UUID, String)] {
        let active = Set(labels.labels.map(\.id))
        return labels.labels.map { ($0.id, $0.name) }
            + filters.labelIDs.filter { !active.contains($0) }.map { ($0, SavedViewsCopy.removedLabel.text) }
    }

    private func choices<ID: Hashable>(_ title: String, selection: Binding<[ID]>, entries: [(ID, String)]) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(entries, id: \.0) { value, name in
                    Toggle(isOn: Binding(get: { selection.wrappedValue.contains(value) }, set: { on in
                        if on {
                            if !selection.wrappedValue.contains(value) { selection.wrappedValue.append(value) }
                        } else {
                            selection.wrappedValue.removeAll { $0 == value }
                        }
                    })) { Text(verbatim: name) }
                    .toggleStyle(.checkbox)
                    .disabled(!selection.wrappedValue.contains(value)
                        && selection.wrappedValue.count >= SaveViewRequest.filterIDLimit)
                }
            }
            .padding(.leading, 12)
        } label: {
            HStack {
                Text(verbatim: title)
                if !selection.wrappedValue.isEmpty {
                    Text(selection.wrappedValue.count, format: .number).foregroundStyle(Tokens.Palette.text2)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func boolean(_ title: String, selection: Binding<Bool?>) -> some View {
        Picker(title, selection: selection) {
            Text(SavedViewsCopy.any.text).tag(nil as Bool?)
            Text(SavedViewsCopy.yes.text).tag(true as Bool?)
            Text(SavedViewsCopy.no.text).tag(false as Bool?)
        }
    }
}
