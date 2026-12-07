import LeverageKit
import SwiftUI

/// The contract editor of a task (HM-49): the Add task form filled in, with
/// Save and Save and send to agents. Presented by the task page.
struct EditContractSheet: View {
    @Bindable var model: EditContractModel
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(AddTaskCopy.changeTaskTitle.text)
                .font(.system(size: 20, weight: .semibold))
                .padding(.bottom, 10)
            if let warning = model.warning {
                Text(warning.text)
                    .font(.system(size: Tokens.FontSize.body))
                    .foregroundStyle(Tokens.Palette.text2)
                    .padding(.bottom, 10)
            }
            ScrollView {
                EditContractFields(model: model)
                    .padding(.trailing, 6)
            }
            if let failureLine = model.failureLine {
                VStack(alignment: .leading, spacing: 4) {
                    if model.savedWithoutSending {
                        Text(AddTaskCopy.savedNotSent.text)
                    }
                    Text(failureLine)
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
                if model.binding?.choice != .completeContract {
                    Button(AddTaskCopy.saveChanges.text) {
                        Task { await model.save() }
                    }
                    .disabled(!model.canSave)
                }
                if model.binding?.choice != .editContract {
                    Button(AddTaskCopy.saveAndSend.text) {
                        Task { await model.saveAndSend() }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSave)
                }
            }
            .padding(.top, 14)
        }
        .padding(Tokens.Spacing.sheet)
        .task { await model.loadAgentActionsSwitch() }
        .frame(width: 480, height: 640)
        .background(Tokens.Palette.sheet)
    }
}

/// The fields of the editor, one under another: Add task's, without Priority,
/// which Edit contract does not carry.
struct EditContractFields: View {
    @Bindable var model: EditContractModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FormField(label: AddTaskCopy.titleLabel.text) {
                TextField(AddTaskCopy.titlePlaceholder.text, text: $model.draft.title)
                    .textFieldStyle(.roundedBorder)
            }
            ExistingContractCriteria(draft: $model.draft)
            FormField(label: AddTaskCopy.detailsLabel.text) {
                PlaceholderEditor(
                    text: $model.draft.details, placeholder: AddTaskCopy.detailsPlaceholder.text, minHeight: 48)
            }
            if model.hasSuggestedContract {
                FormField(label: NeedsYouCopy.reviewCriterionLabel.text) {
                    TextField(NeedsYouCopy.reviewCriterionLabel.text, text: $model.draft.reviewCriterionText, axis: .vertical)
                        .accessibilityLabel(NeedsYouCopy.reviewCriterionLabel.text)
                }
                ContractActionFields(actions: $model.draft.actions, editsConditions: model.agentActionsEnabled)
                FormField(label: NeedsYouCopy.minimumStrengthLabel.text) {
                    TextField(NeedsYouCopy.minimumStrengthLabel.text, text: $model.draft.minimumStrength)
                        .accessibilityLabel(NeedsYouCopy.minimumStrengthLabel.text)
                }
                FormField(label: NeedsYouCopy.taskSpendingLimit.text) {
                    TextField(NeedsYouCopy.amount.text, text: $model.draft.spendingLimit)
                        .accessibilityLabel(NeedsYouCopy.taskSpendingLimit.text)
                }
            }
            ContractTagFields(tags: $model.draft.tags, api: model.api, taskID: model.taskID, allowsBlocked: model.allowsBlockedTag)
            WorkReferenceField(reference: $model.draft.workReference, projectID: model.projectID)
        }
    }
}

/// A supplied criterion may contain several paragraphs. Its editor owns the
/// whole string so an edit to another field cannot change that criterion.
struct ExistingContractCriteria: View {
    @Binding var draft: ContractDraft

    var body: some View {
        if let fields = Binding($draft.individualCriteria) {
            FormField(label: AddTaskCopy.criteriaLabel.text) {
                ForEach(fields) { $field in
                    HStack(alignment: .top) {
                        PlaceholderEditor(text: $field.text, placeholder: AddTaskCopy.criteriaPlaceholder.text)
                            .accessibilityLabel(AddTaskCopy.criteriaLabel.text)
                        Button(AddTaskCopy.removeCriterion.text) {
                            draft.individualCriteria?.removeAll { $0.id == field.id }
                        }
                        .accessibilityLabel(AddTaskCopy.removeCriterion.text)
                    }
                }
                Button(AddTaskCopy.addCriterion.text) {
                    draft.individualCriteria?.append(BuildCriterionField(text: ""))
                }
                .accessibilityLabel(AddTaskCopy.addCriterion.text)
            }
        } else {
            FormField(label: AddTaskCopy.criteriaLabel.text, hint: AddTaskCopy.criteriaHint.text) {
                PlaceholderEditor(text: $draft.criteriaText, placeholder: AddTaskCopy.criteriaPlaceholder.text)
            }
        }
    }
}
