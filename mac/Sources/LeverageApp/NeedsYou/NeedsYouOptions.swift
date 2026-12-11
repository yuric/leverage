import LeverageKit
import SwiftUI

/// The same options and editors appear inside Needs you and the live floor.
struct NeedsYouOptions: View {
    let row: NeedsYouRow
    @Bindable var model: NeedsYouModel
    var sourceID: UUID? = nil
    @FocusState private var editingOther: Bool
    @Environment(ScreenContext.self) private var context: ScreenContext?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(row.solutions.enumerated()), id: \.offset) { index, solution in
                    let label = NeedsYouCopy.numbered(index + 1, text: solution.text)
                    if let entry = NumberedPick(row: row, solution: solution).mention,
                       index == 0 || row.solutions[index - 1].shownValues["mention_id"] != solution.shownValues["mention_id"] {
                        OwnerMentionSource(entry: entry)
                    }
                    if solution.choice == .other {
                        other(label: label)
                    } else {
                        Button(label) {
                            selectRow()
                            Task { await model.pick(number: index + 1, on: row, sourceID: sourceID) }
                        }
                        .accessibilityLabel(label)
                        if solution.recommended {
                            Text(NeedsYouCopy.recommended.text).font(.caption.bold())
                            if let reason = solution.attributedReason { Text(verbatim: reason).font(.caption) }
                        }
                    }
                }
                if sourceID != nil {
                    if let progress = model.progressLine(row.id) { Text(verbatim: progress).font(.caption) }
                    if let failure = model.failure(for: row.id) {
                        Text(verbatim: failure).foregroundStyle(Tokens.Tone.stop.foreground)
                    }
                }
                if let response = row.item?.latestResponse {
                    Text(verbatim: response.text)
                    Text(verbatim: response.readAt == nil ? NeedsYouCopy.saved.text : NeedsYouCopy.readBy.filled(
                        ["agent": row.item?.agentName ?? NeedsYouCopy.anAgent.text])).font(.caption)
                }
                ForEach(row.item?.notes ?? row.localNotes) { note in
                    if let text = note.text {
                        HStack(alignment: .firstTextBaseline) {
                            Text(verbatim: text)
                            Text(note.createdAt, format: .dateTime).font(.caption)
                        }
                    }
                }
                if row.hasTaskComment || model.commentedItems.contains(row.id) {
                    Text(NeedsYouCopy.addedComment.text).font(.caption.bold())
                    Text(NeedsYouCopy.closingCondition(row.kind)).font(.caption)
                }
            }
            .disabled(model.isBusy(row.id))
            if sourceID != nil, model.isWaitingForSignInCode(row.id) {
                SignInCodeEntryView(
                    code: Binding(
                        get: { model.signInCodeInput(for: row.id) },
                        set: { model.setSignInCodeInput($0, for: row.id) }),
                    canSubmit: model.canSubmitSignInCode(row.id),
                    error: model.signInCodeFailure(for: row.id),
                    onSubmit: { Task { await model.submitSignInCode(for: row.id) } },
                    onDisappearDiscard: { model.discardSignInCodeInput(for: row.id) }
                )
            }
        }
        .onChange(of: model.otherFocus == row.id && model.otherSourceID == sourceID, initial: true) { _, requested in
            if requested { editingOther = true }
        }
        .onChange(of: editingOther) { _, focused in
            if focused {
                selectRow()
                if model.otherFocus != row.id || model.otherSourceID != sourceID {
                    model.focusOther(on: row, sourceID: sourceID)
                }
            } else if model.otherFocus == row.id && model.otherSourceID == sourceID { model.otherFocus = nil }
        }
    }

    private func selectRow() {
        if context?.navigator.place == .needsYou { context?.navigator.selectedInboxID = row.id }
    }

    private var draft: OtherSolutionDraft? {
        guard let draft = model.otherDrafts[row.id], draft.sourceID == sourceID else { return nil }
        return draft
    }

    private func other(label: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(label, text: Binding(
                get: { draft?.text ?? "" },
                set: { model.typeOther($0, on: row, sourceID: sourceID) }), axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...5)
                .focused($editingOther)
                .accessibilityLabel(label)
            if editingOther || draft?.text.isEmpty == false {
                HStack {
                    if row.kind == .accessRequest {
                        submitOther(.saveResponse)
                        submitOther(.settleRequest, settles: true)
                    } else {
                        submitOther(row.kind == .questionPassedOn ? .sendAnswer : (row.taskID == nil ? .saveNote : .addComment))
                    }
                }
                .disabled(!model.otherCanSubmit(row.id))
            }
        }
    }

    static func existingAgentNames(context: ScreenContext, model: NeedsYouModel) -> [String] {
        context.setup.facts.agents.map(\.name)
            + model.names.seats.values.map(\.name)
            + model.names.pages.values.flatMap { $0.names.filter { $0.kind == .seat }.map(\.name) }
    }

    private func submitOther(_ copy: NeedsYouCopy, settles: Bool = false) -> some View {
        Button(copy.text) {
            guard let draft else { return }
            Task { await model.submitOther(draft, settles: settles) }
        }
            .accessibilityLabel(copy.text)
    }
}

// Present once per screen. A refresh can remove the originating row while
// the owner is editing; the sheet keeps its original snapshot until submission.
extension View {
    func needsYouSolutionSheets(model: NeedsYouModel) -> some View {
        modifier(NeedsYouSolutionPresentation(model: model))
    }
}

private struct NeedsYouSolutionPresentation: ViewModifier {
    let model: NeedsYouModel
    @Environment(ScreenContext.self) private var context: ScreenContext?

    func body(content: Content) -> some View {
        content.spotlightSheet(item: Binding(get: { model.solutionEditor },
                                             set: { if $0 == nil { model.dismissSolution() } })) { pick in
            solutionSheet(pick)
                .interactiveDismissDisabled(model.isBusy(pick.id) || model.contractEditor?.isBusy == true)
        }
        .spotlightAlert(NeedsYouCopy.unavailableOption.text, isPresented: Binding(
            get: { model.unavailableSolution != nil },
            set: { if !$0 { model.unavailableSolution = nil } }
        )) {
            Button(NeedsYouCopy.acknowledge.text) { model.unavailableSolution = nil }
                .accessibilityLabel(NeedsYouCopy.acknowledge.text)
        } message: {
            if let heading = model.unavailableSolution { Text(verbatim: heading) }
        }
    }

    @ViewBuilder
    private func solutionSheet(_ pick: NumberedPick) -> some View {
        if let editor = model.contractEditor {
            EditContractSheet(model: editor, cancel: model.dismissSolution)
        } else if pick.solution.choice == .connectSeat, let context {
            ConnectAgentSheet(binding: pick.binding,
                              existingAgentNames: NeedsYouOptions.existingAgentNames(context: context, model: model),
                              connected: { Task { await model.load() } },
                              finish: model.dismissSolution, addLogin: {
                                  model.dismissSolution()
                                  context.navigator.presentAddCredential()
                              }).environment(context)
        } else {
            NumberedSolutionSheet(pick: pick, model: model)
        }
    }
}

private struct NumberedSolutionSheet: View {
    let pick: NumberedPick
    @Bindable var model: NeedsYouModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: pick.solution.text).font(.headline)
            switch pick.solution.choice {
            case .reply:
                if let entry = pick.mention { OwnerMentionSource(entry: entry) }
                TextField(ChatCopy.writeReply.text, text: $model.solutionText, axis: .vertical)
                    .lineLimit(2...8)
                    .accessibilityLabel(ChatCopy.writeReply.text)
                if model.solutionText.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count
                    > AddCommentRequest.textLimit {
                    Text(ChatCopy.textTooLong.text).foregroundStyle(Tokens.Tone.stop.foreground)
                }
            case .overrideOnce:
                TextField(NeedsYouCopy.letThroughPlaceholder.text, text: $model.solutionText, axis: .vertical)
                    .accessibilityLabel(NeedsYouCopy.letThroughPlaceholder.text)
            case .changeBudget, .raiseCap:
                TextField(NeedsYouCopy.amount.text, text: $model.solutionText)
                    .accessibilityLabel(NeedsYouCopy.amount.text)
                if model.failure(for: pick.id) == nil {
                    let raisingCap = pick.solution.choice == .raiseCap
                    Text((raisingCap ? NeedsYouCopy.solutionIncreaseHint : .solutionAmountHint).text)
                        .font(.caption)
                        .foregroundStyle(raisingCap && model.solutionCapInvalid ? Tokens.Tone.stop.foreground : .secondary)
                }
            case .returnForRework:
                ReworkCriteriaToggles(selection: Binding(
                    get: { ReworkSelection(criteria: model.solutionCriteria, selected: model.selectedSolutionCriteria) },
                    set: { model.selectedSolutionCriteria = $0.selected }))
            case .markDone, .waive:
                Text(NeedsYouCopy.chooseAction.text)
                ForEach(model.selectableActions, id: \.id) { action in
                    Button(action.description) { Task { await model.confirmSolution(actionID: action.id) } }
                        .accessibilityLabel(action.description)
                }
            case .cancel:
                Text(NeedsYouCopy.cancelQuestion.text)
                if pick.row.actionMayHaveStarted { Text(NeedsYouCopy.startedWarning.text) }
            case .remove: Text(CredentialsCopy.removeMessage.text)
            case .turnRuleOff: Text(NeedsYouCopy.turnOffQuestion.text)
            default: EmptyView()
            }
            if let failure = model.failure(for: pick.id) { Text(verbatim: failure).foregroundStyle(Tokens.Tone.stop.foreground) }
            HStack {
                Spacer()
                Button(NeedsYouCopy.goBack.text) { model.dismissSolution() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(NeedsYouCopy.goBack.text)
                if ![InboxChoice.waive, .markDone].contains(pick.solution.choice) {
                    Button(confirmText) { Task { await model.confirmSolution() } }
                        .accessibilityLabel(confirmText)
                        .disabled(!model.canConfirmSolution)
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .disabled(model.isBusy(pick.id))
        .padding(20)
        .frame(width: 420)
    }

    private var confirmText: String {
        switch pick.solution.choice {
        case .reply: ChatCopy.send.text
        case .cancel: NeedsYouCopy.cancelConfirm.text
        case .remove: CredentialsCopy.remove.text
        case .overrideOnce: NeedsYouCopy.letThroughConfirm.text
        case .turnRuleOff: NeedsYouCopy.turnOffConfirm.text
        case .changeBudget, .raiseCap: NeedsYouCopy.saveAmount.text
        default: pick.solution.text
        }
    }
}
