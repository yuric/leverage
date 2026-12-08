import Foundation
import LeverageKit
import SwiftUI

/// The Add task sheet (MA-13). Built with no arguments; the shell presents it
/// and puts its `ScreenContext` in the environment. After a save it calls
/// `finishAddTask()`, which closes the sheet and shows the board.
struct AddTaskSheet: View {
    @Environment(ScreenContext.self) private var context
    @State private var box = ScreenModelBox<AddTaskModel>()

    var body: some View {
        let navigator = context.navigator
        let model = box.model {
            AddTaskModel(api: context.owner, boardFilter: navigator.boardFilter, onSaved: { navigator.finishAddTask() })
        }
        AddTaskForm(model: model, projects: context.paneProjects, labels: context.workspaceLabels,
                    cancel: { navigator.isAddTaskPresented = false })
            .task { await model.loadRules() }
    }
}

/// A text area that shows a placeholder while it is empty.
struct PlaceholderEditor: View {
    @Binding var text: String
    let placeholder: String
    var minHeight: CGFloat = 64

    var body: some View {
        TextEditor(text: $text)
            .font(.system(size: Tokens.FontSize.body))
            .scrollContentBackground(.hidden)
            .padding(4)
            .frame(minHeight: minHeight)
            .background(
                Tokens.Palette.control, in: RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous)
                    .strokeBorder(Tokens.Palette.line, lineWidth: 1)
            )
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(verbatim: placeholder)
                        .font(.system(size: Tokens.FontSize.body))
                        .foregroundStyle(Tokens.Palette.placeholder)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 12)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// One labelled field of a form.
struct FormField<Content: View>: View {
    let label: String
    var hint: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label)
                .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                .foregroundStyle(Tokens.Palette.text2)
            content
            if let hint {
                Text(verbatim: hint)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
            }
        }
    }
}

/// The form itself, drawn from its model.
struct AddTaskForm: View {
    @Bindable var model: AddTaskModel
    var projects: [Project] = []
    var labels: WorkspaceLabelsModel? = nil
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(AddTaskCopy.sheetTitle.text)
                .font(.system(size: 20, weight: .semibold))
                .padding(.bottom, 14)
            ScrollView {
                AddTaskFields(model: model, projects: projects, labels: labels)
                    .disabled(model.isBusy)
                    .padding(.trailing, 6)
            }
            Text(model.footnote.text)
                .font(.system(size: Tokens.FontSize.small))
                .foregroundStyle(Tokens.Palette.text2)
                .padding(.top, 12)
            if model.ideaDropsCriteria {
                Text(AddTaskCopy.ideaKeepsNoCriteria.text)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
                    .padding(.top, 4)
            }
            if let failure = model.failure {
                VStack(alignment: .leading, spacing: 4) {
                    if model.savedWithoutContract {
                        Text(AddTaskCopy.savedNotSent.text)
                    }
                    Text(failure.text)
                }
                .font(.system(size: Tokens.FontSize.body, weight: .medium))
                .foregroundStyle(Tokens.Tone.stop.foreground)
                .padding(.top, 8)
            }
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                if model.isBusy {
                    ProgressView().controlSize(.small)
                    Text(AddTaskCopy.saving.text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                }
                Button(AddTaskCopy.cancel.text, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(AddTaskCopy.saveAsIdea.text) {
                    Task { await model.saveAsIdea() }
                }
                .disabled(!model.canSaveAsIdea)
                Button(AddTaskCopy.save.text) {
                    Task { await model.save() }
                }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canSave)
            }
            .padding(.top, 14)
        }
        .padding(Tokens.Spacing.sheet)
        .frame(width: 480, height: 640)
        .background(Tokens.Palette.sheet)
    }
}

/// The fields of the form, one under another.
struct AddTaskFields: View {
    @Bindable var model: AddTaskModel
    var projects: [Project] = []
    var labels: WorkspaceLabelsModel? = nil
    @FocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
                FormField(label: AddTaskCopy.titleLabel.text) {
                    TextField(AddTaskCopy.titlePlaceholder.text, text: $model.title)
                        .textFieldStyle(.roundedBorder)
                        .focused($titleFocused)
                }
                FormField(label: AddTaskCopy.criteriaLabel.text, hint: model.criteriaHint.text) {
                    PlaceholderEditor(text: $model.criteriaText, placeholder: AddTaskCopy.criteriaPlaceholder.text)
                }
                FormField(label: AddTaskCopy.detailsLabel.text) {
                    PlaceholderEditor(
                        text: $model.details, placeholder: AddTaskCopy.detailsPlaceholder.text, minHeight: 48)
                }
                FormField(label: AddTaskCopy.projectLabel.text) {
                    Picker(AddTaskCopy.projectLabel.text, selection: $model.projectID) {
                        ForEach(model.projectChoices(projects)) { choice in
                            Text(verbatim: choice.name).tag(choice.id)
                        }
                    }
                    .labelsHidden()
                    .disabled(!model.canChooseProject)
                }
                ContractActionFields(actions: $model.actions, editsConditions: model.agentActionsEnabled)
                FormField(label: AddTaskCopy.priorityLabel.text) {
                    Picker(AddTaskCopy.priorityLabel.text, selection: $model.priority) {
                        Text(AddTaskCopy.priorityLow.text).tag(Priority.low)
                        Text(AddTaskCopy.priorityNormal.text).tag(Priority.normal)
                        Text(AddTaskCopy.priorityHigh.text).tag(Priority.high)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                if let labels {
                    FormField(label: BoardListCopy.labels.text) {
                        AddTaskLabels(labels: labels, selection: $model.selectedLabelIDs)
                            .disabled(!model.canChooseLabels)
                    }
                }
                ContractTagFields(tags: $model.tags, api: model.api, allowsWait: model.waitTagsOffered)
                WorkReferenceField(reference: $model.workReference, projectID: model.projectID)
        }
        .onChange(of: projects, initial: true) { _, projects in model.updateProjects(projects) }
        .onAppear { titleFocused = true }
    }
}

struct ContractActionFields: View {
    @Binding var actions: [OutwardActionDraft]
    /// True only while the server's agent actions switch is on (FR-210):
    /// then a condition can be added or changed. Otherwise an existing one is
    /// shown and can be removed.
    var editsConditions = false

    var body: some View {
        FormField(
            label: AddTaskCopy.actionsLabel.text,
            hint: actions.contains { $0.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ? AddTaskCopy.actionDescriptionHint.text : nil
        ) {
            ForEach($actions) { $action in
                VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Picker(AddTaskCopy.actionKindLabel.text, selection: $action.kind) {
                        ForEach(AddTaskModel.offeredKinds(keeping: action.kind), id: \.self) { kind in
                            Text(AddTaskCopy.actionKind(kind).text).tag(kind)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    TextField(AddTaskCopy.actionDescription.text, text: $action.description)
                        .textFieldStyle(.roundedBorder)
                    Button(AddTaskCopy.removeAction.text) { actions.removeAll { $0.id == action.id } }
                }
                if let note = Self.agentNote(action) {
                    Text(note.text)
                        .font(.system(size: Tokens.FontSize.small, weight: action.losesAgentMark ? .semibold : .regular))
                        .foregroundStyle(action.losesAgentMark ? Tokens.Palette.text : Tokens.Palette.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if action.kind != .deploy {
                    if editsConditions {
                        TextField(AddTaskCopy.actionConditionPlaceholder.text, text: $action.condition)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: action.condition) { _, text in
                                if text.count > OutwardActionDraft.conditionLimit {
                                    action.condition = String(text.prefix(OutwardActionDraft.conditionLimit))
                                }
                            }
                    } else if !action.condition.isEmpty {
                        HStack {
                            Text(AddTaskCopy.actionConditionShown.filled(["condition": action.condition]))
                                .font(.system(size: Tokens.FontSize.small))
                                .foregroundStyle(Tokens.Palette.text2)
                            Button(AddTaskCopy.removeCondition.text) { action.condition = "" }
                        }
                    }
                }
                }
            }
            Button(AddTaskCopy.addAction.text) { actions.append(OutwardActionDraft()) }
        }
    }

    /// What the form says under an action an agent added (FR-211, FR-212):
    /// that only the owner approves it, or, once its kind or description
    /// changed, that it becomes the owner's. Nothing for any other action, so
    /// the form is as it was for a task with none.
    static func agentNote(_ action: OutwardActionDraft) -> AddTaskCopy? {
        guard action.agentMark != nil else { return nil }
        return action.losesAgentMark ? .actionBecomesOwners : .actionAddedByAgent
    }
}
