import Foundation
import LeverageKit
import MacInteractionKit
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
            AddTaskModel(api: context.owner, boardFilter: navigator.boardFilter,
                         outcome: { [weak recorder = context.interactions?.recorder] name in recorder?.outcome(name) },
                         onSaved: { navigator.finishAddTask() })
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

/// Option B Prompt-First Create Task sheet drawn from its model.
struct AddTaskForm: View {
    @Bindable var model: AddTaskModel
    var projects: [Project] = []
    var labels: WorkspaceLabelsModel? = nil
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(AddTaskCopy.promptSheetTitle.text)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Tokens.Palette.text)
            AddTaskFields(model: model, projects: projects, labels: labels)
                .disabled(model.isBusy)
            if model.ideaDropsCriteria {
                Text(AddTaskCopy.ideaKeepsNoCriteria.text)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
            }
            if let failure = model.failure {
                VStack(alignment: .leading, spacing: 4) {
                    if model.savedWithoutContract {
                        Text(AddTaskCopy.promptSavedNotSent.text)
                    }
                    Text(failure.text)
                }
                .font(.system(size: Tokens.FontSize.body, weight: .medium))
                .foregroundStyle(Tokens.Tone.stop.foreground)
            }
            Rectangle()
                .fill(Tokens.Palette.lineSoft)
                .frame(height: 1)
            HStack(spacing: 8) {
                Button {
                    Task { await model.saveAsIdea() }
                } label: {
                    Text(AddTaskCopy.saveAsIdea.text)
                        .font(.system(size: Tokens.FontSize.body, weight: .medium))
                        .foregroundStyle(Tokens.Palette.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(model.canSaveAsIdea ? 1 : 0.45)
                .disabled(!model.canSaveAsIdea)
                Spacer(minLength: 0)
                if model.isBusy {
                    ProgressView().controlSize(.small)
                    Text(AddTaskCopy.saving.text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                }
                Button(AddTaskCopy.cancel.text, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(AddTaskCopy.startTask.text) {
                    Task { await model.save() }
                }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canSave)
            }
        }
        .padding(Tokens.Spacing.sheet)
        .frame(width: 520)
        .background(Tokens.Palette.sheet)
    }
}

/// Option B Prompt Box Card, Ready banner, and collapsible Advanced drawer.
struct AddTaskFields: View {
    @Bindable var model: AddTaskModel
    var projects: [Project] = []
    var labels: WorkspaceLabelsModel? = nil
    @FocusState private var promptFocused: Bool
    @State private var showsAdvanced: Bool
    @State private var showingWorkPopover = false

    init(model: AddTaskModel, projects: [Project] = [], labels: WorkspaceLabelsModel? = nil) {
        self.model = model
        self.projects = projects
        self.labels = labels
        _showsAdvanced = State(initialValue: model.hasAdvancedCustomizations)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            promptBox
            readyBanner
            advancedSection
        }
        .onChange(of: projects, initial: true) { _, projects in model.updateProjects(projects) }
        .onAppear { promptFocused = true }
    }

    private var promptBox: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            TextEditor(text: $model.prompt)
                .font(.system(size: 13.5))
                .scrollContentBackground(.hidden)
                .focused($promptFocused)
                .accessibilityLabel(AddTaskCopy.promptPlaceholder.text)
                .padding(.horizontal, 9)
                .padding(.top, 10)
                .padding(.bottom, 6)
                .frame(minHeight: 112, maxHeight: 170)
                .overlay(alignment: .topLeading) {
                    if model.prompt.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(AddTaskCopy.promptPlaceholder.text)
                            Text(AddTaskCopy.promptExample.text)
                        }
                        .font(.system(size: 13.5))
                        .foregroundStyle(Tokens.Palette.placeholder)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
            Rectangle()
                .fill(Tokens.Palette.lineSoft)
                .frame(height: 1)
            promptBar
        }
        .background(Tokens.Palette.control, in: shape)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(promptFocused ? Tokens.Palette.focus : Tokens.Palette.line, lineWidth: promptFocused ? 1.5 : 1)
        )
    }

    private var promptBar: some View {
        HStack(spacing: 7) {
            projectMenu
            workAttachmentButton
            Spacer(minLength: 4)
            priorityMenu
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Tokens.Palette.inset)
    }

    private var projectMenu: some View {
        let projectName = model.selectedProjectName(in: projects)
        return Menu {
            ForEach(model.projectChoices(projects)) { choice in
                Button {
                    model.projectID = choice.id
                } label: {
                    if choice.id == model.projectID {
                        Label(choice.name, systemImage: "checkmark")
                    } else {
                        Text(verbatim: choice.name)
                    }
                }
            }
        } label: {
            PromptBarPill(
                systemImage: "folder",
                title: projectName,
                isActive: model.projectID != nil,
                showsChevron: true,
                maxLabelWidth: 165
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!model.canChooseProject)
        .accessibilityLabel(AddTaskCopy.projectLabel.text)
        .accessibilityValue(projectName)
    }

    private var workAttachmentButton: some View {
        let trimmed = model.workReference.trimmingCharacters(in: .whitespacesAndNewlines)
        let badge = model.workReferenceBadge
        return Button {
            showingWorkPopover = true
        } label: {
            PromptBarPill(
                systemImage: "paperclip",
                title: badge ?? AddTaskCopy.workAttachment.text,
                isActive: badge != nil,
                showsChevron: false
            )
        }
        .buttonStyle(.plain)
        .help(trimmed.isEmpty ? AddTaskCopy.workAttachment.text : trimmed)
        .accessibilityLabel(AddTaskCopy.workLabel.text)
        .accessibilityValue(trimmed.isEmpty ? AddTaskCopy.workAttachment.text : trimmed)
        .spotlightPopover(isPresented: $showingWorkPopover) {
            VStack(alignment: .leading, spacing: 10) {
                WorkReferenceField(reference: $model.workReference, projectID: model.projectID)
                if !trimmed.isEmpty {
                    HStack {
                        Spacer(minLength: 0)
                        Button(AddTaskCopy.clearWorkReference.text) {
                            model.workReference = ""
                        }
                        .buttonStyle(.link)
                    }
                }
            }
            .padding(14)
            .frame(width: 400)
        }
    }

    private var priorityMenu: some View {
        let current = model.priorityCopy.text
        return Menu {
            ForEach(Priority.allCases, id: \.self) { level in
                Button {
                    model.priority = level
                } label: {
                    if level == model.priority {
                        Label(AddTaskModel.priorityCopy(for: level).text, systemImage: "checkmark")
                    } else {
                        Text(AddTaskModel.priorityCopy(for: level).text)
                    }
                }
            }
        } label: {
            PromptBarPill(
                dotColor: priorityColor(model.priority),
                title: current,
                isActive: model.priority != .normal,
                showsChevron: true
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!model.canChooseProject)
        .accessibilityLabel(AddTaskCopy.priorityLabel.text)
        .accessibilityValue(current)
    }

    private func priorityColor(_ priority: Priority) -> Color {
        switch priority {
        case .low: Tokens.Palette.muted
        case .normal: Tokens.Palette.primary
        case .high: Tokens.Palette.stopBar
        }
    }

    private var readyBanner: some View {
        let bannerCopy = model.hasTypedCriteria ? model.footnote : model.readyBannerCopy
        return HStack(alignment: .center, spacing: 7) {
            Circle()
                .fill(Tokens.Palette.ok)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(bannerCopy.text)
                .font(.system(size: 11.5))
                .foregroundStyle(Tokens.Palette.text2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous)
                .strokeBorder(Tokens.Palette.lineSoft, lineWidth: 1)
        )
    }

    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(Tokens.Palette.lineSoft)
                .frame(height: 1)
                .padding(.bottom, 8)
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { showsAdvanced.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(showsAdvanced ? 90 : 0))
                    Text(AddTaskCopy.advancedTitle.text)
                        .font(.system(size: Tokens.FontSize.small, weight: .medium))
                    Spacer(minLength: 8)
                    Text(AddTaskCopy.advancedSummary.text)
                        .font(.system(size: 11))
                        .foregroundStyle(Tokens.Palette.placeholder)
                }
                .foregroundStyle(Tokens.Palette.muted)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AddTaskCopy.advancedTitle.text)

            if showsAdvanced {
                ScrollView {
                    advancedBody
                        .padding(12)
                }
                .frame(minHeight: 160, maxHeight: 280)
                .background(
                    Tokens.Palette.surface,
                    in: RoundedRectangle(cornerRadius: Tokens.Radius.tab, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Tokens.Radius.tab, style: .continuous)
                        .strokeBorder(Tokens.Palette.lineSoft, lineWidth: 1)
                )
                .padding(.top, 8)
            }
        }
    }

    private var advancedBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(AddTaskCopy.customTitleLabel.text)
                        .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                        .foregroundStyle(Tokens.Palette.text2)
                    Spacer(minLength: 4)
                    Text(AddTaskCopy.customTitleHint.text)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Tokens.Palette.muted)
                }
                TextField(AddTaskCopy.customTitlePlaceholder.text, text: $model.customTitle)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(AddTaskCopy.customTitleLabel.text)
            }
            FormField(label: AddTaskCopy.advancedChecksLabel.text) {
                PlaceholderEditor(
                    text: $model.criteriaText,
                    placeholder: AddTaskCopy.advancedChecksPlaceholder.text,
                    minHeight: 54
                )
            }
            ContractActionFields(actions: $model.actions, editsConditions: model.agentActionsEnabled)
            if let labels {
                FormField(label: BoardListCopy.labels.text) {
                    AddTaskLabels(labels: labels, selection: $model.selectedLabelIDs)
                        .disabled(!model.canChooseLabels)
                }
            }
            ContractTagFields(tags: $model.tags, api: model.api, allowsWait: model.waitTagsOffered)
        }
    }
}

private struct PromptBarPill: View {
    var systemImage: String?
    var dotColor: Color?
    let title: String
    let isActive: Bool
    let showsChevron: Bool
    var maxLabelWidth: CGFloat? = nil

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous)
        HStack(spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
            }
            if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
            }
            Text(verbatim: title)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: maxLabelWidth)
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .opacity(0.75)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .foregroundStyle(isActive ? Tokens.Tone.info.foreground : Tokens.Palette.text2)
        .background(isActive ? Tokens.Tone.info.background : Tokens.Palette.sheet, in: shape)
        .overlay(
            shape.strokeBorder(
                isActive ? Tokens.Palette.primary.opacity(0.35) : Tokens.Palette.line,
                lineWidth: 1
            )
        )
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
