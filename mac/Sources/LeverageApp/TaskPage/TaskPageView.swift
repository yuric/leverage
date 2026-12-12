import AppKit
import LeverageKit
import SwiftUI

/// The task page, opened from a card (MA-9). Built with no arguments: it shows
/// the task the navigator has open. The shell draws "Back to the board".
struct TaskPageView: View {
    @Environment(ScreenContext.self) private var context

    var body: some View {
        if let presentation = context.navigator.taskPresentation {
            TaskPageHost(presentation: presentation).id(presentation.id)
        } else {
            Text(TaskPageCopy.noTask.text)
                .font(.system(size: Tokens.FontSize.body))
                .foregroundStyle(Tokens.Palette.text2)
        }
    }
}

/// Owns the view model of one task's page for as long as it is open.
private struct TaskPageHost: View {
    let presentation: Navigator.TaskPresentation
    @Environment(ScreenContext.self) private var context
    var body: some View {
        let model = context.taskPageModel(for: presentation)
        TaskPageContent(model: model, projects: context.paneProjects.filter { $0.contentDeletedAt == nil })
            .task {
                model.attach(to: context.feed)
                await model.loadOnPresentation()
            }
            .onDisappear { model.detach() }
    }
}

/// What the page draws from its model.
struct TaskPageContent: View {
    @Bindable var model: TaskPageModel
    var projects: [Project] = []
    @Environment(ScreenContext.self) private var context: ScreenContext?

    var body: some View {
        switch model.state {
        case .loading:
            plain(TaskPageCopy.loading.text)
        case .notFound:
            plain(ShellCopy.transportNotFound.text)
        case .signedOut:
            plain(ShellCopy.transportUnauthenticated.text)
        case .failed(let copy) where model.page == nil:
            plain(copy.text, tone: Tokens.Tone.stop.foreground)
        case .loaded, .failed:
            page
        }
    }

    private func plain(_ text: String, tone: Color = Tokens.Palette.text2) -> some View {
        Text(verbatim: text)
            .font(.system(size: Tokens.FontSize.body))
            .foregroundStyle(tone)
    }

    private var page: some View {
        ScrollViewReader { reader in
            ScrollView {
                TaskPageBody(model: model)
                    .background { ShortcutViewport().allowsHitTesting(false).accessibilityHidden(true) }
                    .frame(maxWidth: 720, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 6)
                    .padding(.bottom, 12)
            }
            .onChange(of: model.commentAskingAnotherThan) { _, excluded in
                if excluded != nil { reader.scrollTo(TaskCommentsSection.composerID, anchor: .bottom) }
            }
            .task(id: context?.navigator.taskCommentID) {
                guard let id = context?.navigator.taskCommentID else { return }
                model.selectedHistory = .comments
                reader.scrollTo(TaskThreadEntry.ID.comment(id), anchor: .center)
            }
        }
        .spotlightSheet(
            isPresented: Binding(get: { model.editor != nil }, set: { if !$0 { model.endEditing() } })
        ) {
            if let editor = model.editor {
                EditContractSheet(model: editor, cancel: { model.endEditing() })
            }
        }
        .spotlightSheet(
            isPresented: Binding(get: { model.letThrough != nil }, set: { if !$0 { model.dismissLetThrough() } })
        ) {
            if let sheet = model.letThrough {
                LetThroughSheet(model: sheet, cancel: { model.dismissLetThrough() })
            }
        }
        .spotlightSheet(
            isPresented: Binding(get: { model.transcript != nil }, set: { if !$0 { model.closeTranscript() } })
        ) {
            if let sheet = model.transcript {
                RunTranscriptSheet(model: sheet, close: { model.closeTranscript() })
            }
        }
        .spotlightSheet(
            isPresented: Binding(get: { model.settings != nil }, set: { if !$0 { model.endChangingSettings() } })
        ) {
            if let settings = model.settings {
                TaskSettingsSheet(model: settings, projects: projects, dismiss: { model.endChangingSettings() })
            }
        }
        .spotlightSheet(isPresented: $model.showsLabelPicker) {
            if let context {
                TaskLabelsSheet(task: model, labels: context.workspaceLabels, dismiss: { model.showsLabelPicker = false })
            }
        }
        .spotlightSheet(isPresented: $model.showsDelegatePicker) {
            DelegatePicker(model: model)
        }
        .spotlightSheet(isPresented: Binding(get: { model.tagCommand != nil }, set: { if !$0 { model.tagCommand = nil } })) {
            if let command = model.tagCommand { TaskTagSheet(model: model, command: command) }
        }
        .spotlightConfirmationDialog(
            (model.isConfirmingDeleteContent ? TaskPageCopy.deleteContentQuestion : .cancelQuestion).text,
            isPresented: Binding(
                get: { model.isConfirmingDeleteContent || model.isConfirmingCancel },
                set: {
                    if !$0 {
                        model.dismissDeleteContent()
                        model.dismissCancel()
                    }
                }),
            titleVisibility: .visible
        ) {
            if model.isConfirmingDeleteContent {
                Button(TaskPageCopy.deleteContent.text, role: .destructive) { Task { await model.confirmDeleteContent() } }
                Button(TaskPageCopy.keepContent.text, role: .cancel) { model.dismissDeleteContent() }
            } else {
                Button(TaskPageCopy.cancelTask.text, role: .destructive) { Task { await model.confirmCancel() } }
                Button(TaskPageCopy.keepTask.text, role: .cancel) { model.dismissCancel() }
            }
        } message: {
            Text(verbatim: model.isConfirmingDeleteContent
                ? TaskPageCopy.deleteContentExplanation.text : model.cancelExplanation)
        }
    }

}

/// The page's sections, one under another.
struct TaskPageBody: View {
    @Bindable var model: TaskPageModel
    @Environment(ScreenContext.self) private var context: ScreenContext?

    private var taskLabels: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(BoardListCopy.labels.text).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(WorkspaceLabelCopy.setLabels.text) { Task { await model.perform(.setLabels) } }
                    .buttonStyle(.link)
                    .disabled(!model.allows(.setLabels))
            }
            if let labels = model.page?.labels, !labels.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), alignment: .leading)], alignment: .leading) {
                    ForEach(labels) { LabelPill(label: $0) }
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if case .failed(let copy) = model.state {
                Text(verbatim: copy.text)
                    .font(.system(size: Tokens.FontSize.body))
                    .foregroundStyle(Tokens.Tone.stop.foreground)
            }
            header
            delegation
            if let line = model.pendingLine { noteBox(line) }
            actions
            if model.needsRoundDecision { roundDecision }
            if let failure = model.actionFailure {
                Text(verbatim: failure.text)
                    .font(.system(size: Tokens.FontSize.body))
                    .foregroundStyle(Tokens.Tone.stop.foreground)
            }
            if model.isContentDeleted {
                noteBox(TaskPageCopy.contentDeleted.text)
            } else {
                if model.showsContractForm { contractForm } else { contract }
                if context != nil { taskLabels }
                TaskTagsSection(model: model)
                criteria
                if !model.actions.isEmpty { ActionsSection(rows: model.actions) }
                if model.liveApp.card != nil { LiveAppCardView(model: model.liveApp) }
                if !model.checks.isEmpty { RuleChecklist(model: model) }
                work
            }
            if let timing = model.timing { TimingSection(timing: timing) }
            history
        }
    }

    // MARK: the pieces

    private var delegation: some View {
        let current = model.delegation?.seat?.name ?? ChatCopy.anyAgent.text
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(ChatCopy.owner.text)
                if model.allows(.delegate) {
                    Button(ChatCopy.delegateName.filled(["agent": current])) { perform(.delegate) }
                        .disabled(model.isBusy)
                } else {
                    Text(ChatCopy.delegateName.filled(["agent": current]))
                }
                if model.canClearDelegate {
                    Button(ChatCopy.clearDelegate.text) { perform(.clearDelegate) }
                        .disabled(model.isBusy)
                }
            }
            if let seat = model.delegation?.seat, model.delegation?.waiting == true {
                Text(ChatCopy.waitingFor.filled(["agent": seat.name]))
                    .foregroundStyle(Tokens.Palette.text2)
            }
        }.font(.callout)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: model.title)
                    .font(.system(size: 20, weight: .semibold))
                if let status = model.status {
                    Text(verbatim: status.statusLine)
                        .font(.system(size: Tokens.FontSize.body))
                        .foregroundStyle(Tokens.Palette.text2)
                    if let chip = status.chip { Chip(text: chip.text, tone: chip.tone) }
                    if let note = status.note { noteBox(note) }
                }
            }
            Spacer(minLength: 0)
            if model.canChangeSettings || model.canCancel || model.canDeleteContent || model.openInboxItemID != nil {
                Menu {
                    if model.canChangeSettings {
                        Button(TaskPageCopy.taskSettings.text) { perform(.changePriority) }
                    }
                    if let id = model.openInboxItemID, let context {
                        Button(CommandMenuCopy.openInNeedsYou.text) {
                            guard model.hasOpenInboxItem(id) else { return }
                            context.navigator.open(inboxItem: id)
                        }
                    }
                    if model.canCancel {
                        Button(TaskPageCopy.cancelTask.text, role: .destructive) { perform(.cancel) }
                    }
                    if model.canDeleteContent {
                        Button(TaskPageCopy.deleteContent.text, role: .destructive) { model.askToDeleteContent() }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel(TaskPageCopy.taskActions.text)
            }
        }
    }

    /// What the owner can do with the task besides cancelling it (HM-45, HM-49).
    @ViewBuilder
    private var actions: some View {
        if model.canMoveToBacklog || model.canChangeTask || model.canPause || model.canContinue {
            HStack(spacing: 10) {
                if model.canMoveToBacklog {
                    Button(TaskPageCopy.moveToBacklog.text) { Task { await model.moveToBacklog() } }
                        .buttonStyle(PrimaryButtonStyle())
                }
                if model.canChangeTask {
                    Button(TaskPageCopy.changeTask.text) { model.beginEditing() }
                }
                if model.canPause {
                    Button(TaskPageCopy.pauseTask.text) { perform(.hold) }
                }
                if model.canContinue {
                    Button(TaskPageCopy.continueTask.text) { perform(.resume) }
                        .buttonStyle(PrimaryButtonStyle())
                }
                if model.isBusy { ProgressView().controlSize(.small) }
            }
        }
    }

    private func perform(_ action: TaskPageCommand) {
        Task { await model.perform(action) }
    }

    private func noteBox(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: Tokens.FontSize.small))
            .foregroundStyle(Tokens.Palette.text2)
            .padding(8)
            .background(
                Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous))
    }

    private var roundDecision: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(TaskPageCopy.pausedAtLimit.text)
                .font(.system(size: Tokens.FontSize.body, weight: .semibold))
            HStack(spacing: 10) {
                Button(TaskPageCopy.allowOneMoreTry.text) { Task { await model.allowAnotherRound() } }
                    .buttonStyle(PrimaryButtonStyle())
                if model.canChangeTask {
                    Button(TaskPageCopy.changeTask.text) { model.beginEditing() }
                }
                Button(TaskPageCopy.cancelTask.text, role: .destructive) { perform(.cancel) }
                if model.isBusy { ProgressView().controlSize(.small) }
            }
            .disabled(model.isBusy)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Tone.stop.background, in: RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
    }

    private func section<Content: View>(_ title: TaskPageCopy, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.text)
                .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                .foregroundStyle(Tokens.Palette.text2)
            content()
        }
    }

    private var contract: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let details = model.details {
                section(.sectionDetails) {
                    Text(verbatim: details).font(.system(size: Tokens.FontSize.body))
                }
            }
            HStack(spacing: 6) {
                Text(AddTaskCopy.priorityLabel.text)
                    .foregroundStyle(Tokens.Palette.text2)
                Text(verbatim: model.priorityText)
            }
            .font(.system(size: Tokens.FontSize.body))
        }
    }

    /// A task left in Backlog: the form filled in, and Send to agents (MA-16).
    private var contractForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(TaskPageCopy.backlogHint.text)
                .font(.system(size: Tokens.FontSize.body))
                .foregroundStyle(Tokens.Palette.text2)
            FormField(label: AddTaskCopy.titleLabel.text) {
                TextField(AddTaskCopy.titlePlaceholder.text, text: $model.draft.title)
                    .textFieldStyle(.roundedBorder)
            }
            ExistingContractCriteria(draft: $model.draft)
            FormField(label: AddTaskCopy.detailsLabel.text) {
                PlaceholderEditor(
                    text: $model.draft.details, placeholder: AddTaskCopy.detailsPlaceholder.text, minHeight: 48)
            }
            WorkReferenceField(reference: $model.draft.workReference, projectID: model.page?.task.projectID)
            if let line = model.draftLine {
                Text(verbatim: line)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
            }
            HStack(spacing: 10) {
                Button(TaskPageCopy.sendToAgents.text) { Task { await model.sendToAgents() } }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!model.canSend)
                if model.canDraftDetails {
                    Button(TaskPageCopy.draftDetails.text) { perform(.draftContract) }
                }
                if model.isBusy {
                    ProgressView().controlSize(.small)
                    Text(TaskPageCopy.sending.text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                }
            }
        }
    }

    private var criteria: some View {
        section(.sectionCriteria) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.criteria) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: row.isDone ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(row.isDone ? Tokens.Palette.ok : Tokens.Palette.text2)
                                .accessibilityHidden(true)
                            Text(verbatim: row.text).font(.system(size: Tokens.FontSize.body))
                            Spacer(minLength: 8)
                            Text(verbatim: row.stateText)
                                .font(.system(size: Tokens.FontSize.small))
                                .foregroundStyle(Tokens.Palette.text2)
                        }
                        ForEach(row.evidence) { evidence in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(verbatim: evidence.kindText)
                                    .font(.system(size: Tokens.FontSize.badge, weight: .semibold))
                                    .foregroundStyle(Tokens.Palette.text2)
                                Text(verbatim: evidence.value)
                                    .font(.system(size: Tokens.FontSize.small))
                                    .textSelection(.enabled)
                            }
                            .padding(.leading, 26)
                        }
                    }
                }
            }
        }
    }

    private var work: some View {
        section(.sectionWork) {
            if let reference = model.workReference {
                Text(verbatim: reference)
                    .font(.system(size: Tokens.FontSize.body))
                    .textSelection(.enabled)
            } else {
                Text(TaskPageCopy.workNotGiven.text)
                    .font(.system(size: Tokens.FontSize.body))
                    .foregroundStyle(Tokens.Palette.text2)
            }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(TaskPageCopy.history.text, selection: $model.selectedHistory) {
                Text(TaskPageCopy.comments.text).tag(TaskPageModel.History.comments)
                Text(TaskPageCopy.activity.text).tag(TaskPageModel.History.activity)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 240)

            switch model.selectedHistory {
            case .comments: TaskCommentsSection(model: model)
            case .activity:
                if !model.runRows.isEmpty {
                    TaskRunsSection(rows: model.runRows, open: { model.openTranscript($0) })
                }
                log
            }
        }
    }

    private var log: some View {
        Group {
            if model.log.isEmpty {
                Text(TaskPageCopy.emptyLog.text)
                    .font(.system(size: Tokens.FontSize.body))
                    .foregroundStyle(Tokens.Palette.text2)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.log) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(entry.at.formatted(date: .abbreviated, time: .shortened))
                                .font(.system(size: Tokens.FontSize.small))
                                .foregroundStyle(Tokens.Palette.text2)
                                .frame(width: 170, alignment: .leading)
                            Text(verbatim: entry.text).font(.system(size: Tokens.FontSize.body))
                            if let run = entry.run {
                                TranscriptButton(run: run, open: { model.openTranscript($0) })
                            }
                        }
                    }
                }
            }
        }
    }
}
