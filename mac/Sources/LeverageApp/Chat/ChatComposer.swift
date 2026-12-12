import SwiftUI

/// The Chat tab and workspace shortcut edit one session-owned draft and send
/// through the same command, including its retry key (FR-125, FR-126).
struct ChatComposer: View {
    @Bindable var model: ChatModel
    let context: ScreenContext
    @Binding var askingAnotherThan: UUID?
    var inline = false
    var searchesEnabled = true

    var body: some View {
        let layout = inline ? AnyLayout(HStackLayout(alignment: .bottom, spacing: 12))
                            : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
        layout {
            VStack(alignment: .leading, spacing: inline ? 8 : 12) {
                MentionComposer(
                    draft: $model.draft, api: context.owner,
                    placeholder: inline ? ChatCopy.workspaceChat.text : ChatCopy.writeMessage.text,
                    allowsAttachments: true, searchesEnabled: searchesEnabled, askingAnotherThan: $askingAnotherThan)
                if model.draft.canRequestTask { switches }
                if model.draft.isTooLong { problem(ChatCopy.textTooLong.text) }
                if !inline, let failure = model.commandFailure { problem(failure.text) }
            }
            Button(ChatCopy.send.text) {
                Task {
                    guard context.subscription.entitlements.isEnabled(.chat) else { return }
                    await model.send()
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .fixedSize()
            .disabled(!model.draft.chatCanSend || model.sending != nil)
        }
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

    private func problem(_ text: String) -> some View {
        Text(verbatim: text).foregroundStyle(Tokens.Tone.stop.foreground)
    }
}
