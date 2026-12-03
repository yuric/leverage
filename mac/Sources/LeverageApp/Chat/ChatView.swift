import LeverageKit
import SwiftUI

struct ChatView: View {
    @Environment(ScreenContext.self) private var context

    var body: some View {
        ChatContent(model: context.chat, context: context)
    }
}

struct ChatContent: View {
    @Bindable var model: ChatModel
    let context: ScreenContext
    @State private var askingAnotherThan: UUID?
    @State private var visibleMessageID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let failure = model.readFailure {
                problem(failure.text)
            } else if !model.hasLoaded {
                Text(ChatCopy.loading.text)
            } else if model.messages.isEmpty {
                Text(ChatCopy.empty.text)
            }
            thread
            Text(ChatCopy.notice.text)
                .font(.callout).foregroundStyle(Tokens.Palette.text2)
            MentionComposer(draft: $model.draft, api: context.owner, placeholder: ChatCopy.writeMessage.text,
                            allowsAttachments: true, askingAnotherThan: $askingAnotherThan)
            if model.draft.canRequestTask { switches }
            if model.draft.isTooLong { problem(ChatCopy.textTooLong.text) }
            if let failure = model.commandFailure { problem(failure.text) }
            Button(ChatCopy.send.text) { Task { await model.send() } }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!model.draft.chatCanSend || model.sending != nil)
        }
        .task(id: context.navigator.chatMessageID) {
            await model.follow(revealing: context.navigator.chatMessageID)
        }
        .spotlightConfirmationDialog(
            ChatCopy.confirmDelete.text,
            isPresented: Binding(get: { model.pendingDeletion != nil },
                                 set: { if !$0 { model.pendingDeletion = nil } }),
            titleVisibility: .visible
        ) {
            if let id = model.pendingDeletion {
                Button(ChatCopy.deleteMessage.text, role: .destructive) { Task { await model.delete(id) } }
            }
        }
    }

    private var thread: some View {
        let sourceID = model.loadedSource(context.navigator.chatMessageID)
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if model.before != nil {
                        Button(ChatCopy.earlier.text) {
                            let first = model.messages.first?.message.id
                            Task {
                                await model.loadEarlier()
                                if let first { reader.scrollTo(first, anchor: .top) }
                            }
                        }.disabled(model.isReading)
                    }
                    ForEach(model.messages, id: \.message.id) { row in
                        bubble(row).id(row.message.id)
                    }
                }
                .scrollTargetLayout()
            }
            .defaultScrollAnchor(.bottom)
            .scrollPosition(id: $visibleMessageID, anchor: .bottom)
            .onChange(of: model.messages.last?.id, initial: true) { previous, newest in
                if context.navigator.chatMessageID == nil && (visibleMessageID == nil || visibleMessageID == previous) {
                    visibleMessageID = newest
                }
            }
            .task(id: sourceID) {
                if let sourceID { reader.scrollTo(sourceID, anchor: .center) }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var switches: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Toggle(ChatCopy.delegate.text, isOn: $model.draft.delegate)
                .disabled(!model.draft.canDelegate)
            Toggle(ChatCopy.newTask.text, isOn: $model.draft.requestsTask)
            if model.draft.requestsTask {
                Picker(ChatCopy.project.text, selection: $model.draft.project) {
                    Text(ChatCopy.chooseProject.text).tag(MentionDraft.ProjectChoice.unselected)
                    Text(AddTaskCopy.noProject.text).tag(MentionDraft.ProjectChoice.noProject)
                    ForEach(context.paneProjects.filter { $0.contentDeletedAt == nil }, id: \.id) { project in
                        Text(verbatim: project.name).tag(MentionDraft.ProjectChoice.project(project.id))
                    }
                }.accessibilityLabel(ChatCopy.project.text)
            }
        }
    }

    private func bubble(_ row: OwnerChatMessage) -> some View {
        let message = row.message
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: message.authorName).fontWeight(.semibold)
                Text(message.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.callout).foregroundStyle(Tokens.Palette.text2)
                Spacer()
                if message.deletedAt == nil {
                    Button(ChatCopy.deleteMessage.text, systemImage: "trash") { model.pendingDeletion = message.id }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .help(ChatCopy.deleteMessage.text)
                        .accessibilityLabel(ChatCopy.deleteMessage.text)
                        .disabled(model.sending != nil)
                }
            }
            Text(verbatim: message.deletedAt == nil ? message.text ?? ChatCopy.deleted.text : ChatCopy.deleted.text).textSelection(.enabled)
            if let task = message.attachedTask {
                if let id = row.taskID {
                    Button { context.navigator.open(task: id) } label: { Text(verbatim: task.title) }
                        .buttonStyle(.link)
                } else {
                    Text(verbatim: task.title)
                }
                Text(AnalyticsCopy.state(task.state).text)
                    .font(.callout).foregroundStyle(Tokens.Palette.text2)
            }
            if message.deletedAt == nil {
                TimelineView(.periodic(from: .now, by: 10)) { timeline in
                    ForEach(row.mentions, id: \.id) { status in
                        let name = status.seatID.flatMap { model.names[$0] } ?? BoardCopy.anAgent.text
                        MentionStatusRow(display: MentionDisplay(status: status, now: timeline.date, name: name),
                                         disabled: model.sending != nil, askAnother: { askAnother(row, status: status) },
                                         askAgain: { Task { await model.askAgain(status) } },
                                         withdraw: { Task { await model.withdraw(status.id) } })
                    }
                }
                outcomes(row)
                if let task = row.requestedTask {
                    Button {
                        context.navigator.open(task: task.id)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(ChatCopy.taskAdded.text).font(.callout)
                            Text(verbatim: task.title)
                            Text(verbatim: task.projectName ?? AddTaskCopy.noProject.text)
                                .font(.callout).foregroundStyle(Tokens.Palette.text2)
                        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .background(Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.control))
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Palette.surface, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func outcomes(_ row: OwnerChatMessage) -> some View {
        if row.outcomes.contains(where: { $0.outcome == .noOrchestrator }) {
            Text(ChatCopy.noOrchestrator.text).foregroundStyle(Tokens.Palette.text2)
        }
        if row.outcomes.contains(where: { $0.outcome == .mentionLimit }) {
            Text(ChatCopy.tooManyMentions.text).foregroundStyle(Tokens.Palette.text2)
        }
        if row.outcomes.contains(where: { $0.outcome == .invalidState }) {
            Text(ChatCopy.mentionUnavailable.text).foregroundStyle(Tokens.Palette.text2)
        }
    }

    private func askAnother(_ row: OwnerChatMessage, status: OwnerMentionStatus) {
        if let id = row.taskID, let task = row.message.attachedTask, model.draft.task == nil {
            model.draft.pickTask(id: id, title: task.title)
        }
        askingAnotherThan = status.seatID
    }

    private func problem(_ text: String) -> some View {
        Text(verbatim: text).foregroundStyle(Tokens.Tone.stop.foreground)
    }
}
