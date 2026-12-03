import LeverageKit
import SwiftUI

/// The same checkbox list is used in Add task and for setting a saved task's labels.
struct WorkspaceLabelChoices: View {
    let model: WorkspaceLabelsModel
    @Binding var selection: Set<UUID>

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let failure = model.readFailure {
                Text(failure.text).foregroundStyle(Tokens.Tone.stop.foreground)
                Button(ShellCopy.tryAgain.text) { Task { await model.load() } }
            } else if model.labels.isEmpty {
                Text((model.isReading ? WorkspaceLabelCopy.loading : .empty).text)
                    .foregroundStyle(Tokens.Palette.text2)
            }
            ForEach(model.labels) { label in
                Toggle(isOn: Binding(get: { selection.contains(label.id) }, set: { selected in
                    if selected { selection.insert(label.id) } else { selection.remove(label.id) }
                })) {
                    LabelPill(label: label)
                }
                .toggleStyle(.checkbox)
                .disabled(!selection.contains(label.id) && selection.count >= SetTaskLabelsRequest.limit)
            }
            if selection.count >= SetTaskLabelsRequest.limit {
                Text(WorkspaceLabelCopy.limit.text).font(.caption).foregroundStyle(Tokens.Palette.text2)
            }
        }
    }
}

struct AddTaskLabels: View {
    let labels: WorkspaceLabelsModel
    @Binding var selection: Set<UUID>
    @State private var choosing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(WorkspaceLabelCopy.choose.text) { choosing = true }
                .spotlightPopover(isPresented: $choosing) {
                    ScrollView {
                        WorkspaceLabelChoices(model: labels, selection: $selection)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .frame(width: 244, height: 240)
                    .task { await labels.load() }
                }
            let chosen = labels.labels.filter { selection.contains($0.id) }
            if !chosen.isEmpty {
                ScrollView(.horizontal) {
                    HStack { ForEach(chosen) { LabelPill(label: $0) } }
                }
            }
        }
    }
}

struct TaskLabelsSheet: View {
    var task: TaskPageModel
    let labels: WorkspaceLabelsModel
    var dismiss: () -> Void
    var onSave: () async -> Void = {}
    @State private var selection: Set<UUID> = []
    @State private var ready = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(WorkspaceLabelCopy.setLabels.text).font(.headline)
            if case .failed(let message) = task.state, task.page == nil {
                Text(message.text).foregroundStyle(Tokens.Tone.stop.foreground)
                Button(ShellCopy.tryAgain.text) { Task { await load() } }
            } else if task.state == .notFound || task.state == .signedOut {
                Text((task.state == .notFound ? ShellCopy.transportNotFound : .transportUnauthenticated).text)
                    .foregroundStyle(Tokens.Tone.stop.foreground)
            } else if ready {
                ScrollView {
                    WorkspaceLabelChoices(model: labels, selection: $selection)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 320)
            } else {
                ProgressView(WorkspaceLabelCopy.loading.text)
            }
            if let failure = task.actionFailure {
                Text(failure.text).foregroundStyle(Tokens.Tone.stop.foreground)
            }
            HStack {
                Spacer()
                Button(AddTaskCopy.cancel.text, action: dismiss).keyboardShortcut(.cancelAction)
                Button(WorkspaceLabelCopy.saveLabels.text) {
                    Task {
                        if await task.changeLabels(to: selection) {
                            dismiss()
                            await onSave()
                        }
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!ready || labels.isReading || labels.readFailure != nil || !task.allows(.setLabels))
            }
        }
        .padding(20)
        .frame(width: 370)
        .disabled(task.isBusy)
        .interactiveDismissDisabled(task.isBusy)
        .task { await load() }
        .onChange(of: labels.labels) { _, updated in
            if ready { selection.formIntersection(updated.map(\.id)) }
        }
    }

    private func load() async {
        await task.loadOnPresentation()
        guard let page = task.page else { return }
        await labels.load()
        selection = Set(page.labels.map(\.id))
        ready = true
    }
}

struct LabelManagerSheet: View {
    let model: WorkspaceLabelsModel
    let dismiss: () -> Void
    @State private var editing: UUID?
    @State private var name = ""
    @State private var colour: LabelColour = .blue
    @State private var removal: WorkspaceLabel?
    @FocusState private var nameFocused: Bool

    private var request: LabelRequest? {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.unicodeScalars.count <= LabelRequest.nameLimit else { return nil }
        return LabelRequest(name: cleaned, colour: colour)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(WorkspaceLabelCopy.manage.text).font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.labels) { label in labelRow(label) }
                    if model.labels.isEmpty, model.readFailure == nil {
                        Text((model.isReading ? WorkspaceLabelCopy.loading : .empty).text)
                            .foregroundStyle(Tokens.Palette.text2)
                    }
                }
            }
            .frame(maxHeight: 240)
            if let failure = model.readFailure {
                Text(failure.text).foregroundStyle(Tokens.Tone.stop.foreground)
                Button(ShellCopy.tryAgain.text) { Task { await model.load() } }
            }
            Divider()
            HStack {
                Text((editing == nil ? WorkspaceLabelCopy.add : .edit).text).font(.headline)
                Spacer()
                if editing != nil {
                    Button(WorkspaceLabelCopy.add.text) { begin(nil) }.buttonStyle(.link)
                }
            }
            HStack {
                TextField(WorkspaceLabelCopy.names.text, text: $name)
                    .focused($nameFocused)
                Picker(WorkspaceLabelCopy.colour.text, selection: $colour) {
                    ForEach(LabelColour.allCases, id: \.self) { colour in
                        Text(WorkspaceLabelCopy.colour(colour)).tag(colour)
                    }
                }
            }
            if name.unicodeScalars.count > LabelRequest.nameLimit {
                Text(WorkspaceLabelCopy.nameLimit.text).font(.caption).foregroundStyle(Tokens.Palette.text2)
            }
            if let failure = model.writeFailure {
                Text(failure.text).foregroundStyle(Tokens.Tone.stop.foreground)
            }
            HStack {
                Spacer()
                Button(WorkspaceLabelCopy.close.text, action: dismiss).keyboardShortcut(.cancelAction)
                Button(WorkspaceLabelCopy.saveLabel.text) {
                    guard let request else { return }
                    let change = editing.map { WorkspaceLabelsModel.Change.edit($0, request) } ?? .create(request)
                    Task { if await model.perform(change) { begin(nil) } }
                }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(request == nil || model.readFailure != nil)
            }
        }
        .padding(20)
        .frame(width: 460)
        .disabled(model.isBusy)
        .interactiveDismissDisabled(model.isBusy)
        .task { await model.load() }
        .spotlightConfirmationDialog(
            WorkspaceLabelCopy.removeQuestion.filled(["label": removal?.name ?? ""]),
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
            titleVisibility: .visible, presenting: removal
        ) { label in
            Button(WorkspaceLabelCopy.remove.text, role: .destructive) {
                Task {
                    if await model.perform(.remove(label.id)), editing == label.id { begin(nil) }
                }
            }
        } message: { _ in Text(WorkspaceLabelCopy.removeExplanation.text) }
    }

    private func labelRow(_ label: WorkspaceLabel) -> some View {
        HStack {
            LabelPill(label: label)
            Spacer()
            Button(WorkspaceLabelCopy.edit.text) { begin(label) }
                .accessibilityHint(label.name)
            Button(WorkspaceLabelCopy.remove.text, role: .destructive) { removal = label }
                .accessibilityHint(label.name)
        }
    }

    private func begin(_ label: WorkspaceLabel?) {
        editing = label?.id
        name = label?.name ?? ""
        colour = label?.colour ?? .blue
        nameFocused = true
    }
}
