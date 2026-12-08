import LeverageKit
import SwiftUI

struct TaskTagsSection: View {
    let model: TaskPageModel
    @Environment(ScreenContext.self) private var context: ScreenContext?

    var body: some View {
        if let page = model.page, model.canManageTags || !(page.tags ?? []).isEmpty || !(page.inverseTags ?? []).isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(TaskTagCopy.tags).font(.headline)
                ForEach(page.tags ?? []) { entry in
                    let text = TaskTagCopy.label(kind: entry.tag.kind, title: entry.relatedTask?.title, statement: entry.tag.statement)
                    let tone = tone(for: entry.tag)
                    if let target = entry.tag.targetTaskID, let related = entry.relatedTask {
                        link(text, state: related.state, taskID: target).tint(tone.foreground)
                    } else {
                        Text(verbatim: text).foregroundStyle(tone.foreground)
                    }
                    if let history = TaskTagCopy.history(entry.tag, events: page.events, names: page.names) {
                        Text(verbatim: history).font(.caption)
                    }
                }
                ForEach(page.inverseTags ?? []) { entry in
                    link(TaskTagCopy.inverse(entry), state: entry.sourceTask.state, taskID: entry.tag.taskID)
                        .tint(tone(for: entry.tag).foreground)
                }
                HStack {
                    ForEach([TaskPageCommand.addTag, .changeTag, .removeTag, .resolveTag].filter(model.allows), id: \.self) { action in
                        Button(action.title) { Task { await model.perform(action) } }.accessibilityLabel(action.title)
                    }
                }
                if page.task.state == .ready, let ids = page.blockedReleaseSeatIDs, !ids.isEmpty {
                    let names = ids.map { id in page.names.first { $0.kind == .seat && $0.id == id }?.name ?? BoardCopy.anAgent.text }
                    let title = TaskTagCopy.offer(ListFormatter.localizedString(byJoining: names))
                    Button(title) { Task { await model.updateTag(.offerAgain(ids)) } }.accessibilityLabel(title)
                }
            }.disabled(model.isBusy)
        }
    }

    private func tone(for tag: TaskTag) -> Tokens.Tone {
        if tag.state == .resolved { return .done }
        return tag.kind == .blocked ? .stop : .wait
    }

    private func link(_ title: String, state: TaskState, taskID: UUID) -> some View {
        let text = TaskTagCopy.relatedTitle(title, state: state)
        return Button(text) { context?.navigator.open(task: taskID) }
            .disabled(context == nil).accessibilityLabel(text)
    }
}

struct TaskTagSheet: View {
    let model: TaskPageModel
    let command: TaskPageCommand
    @Environment(ScreenContext.self) private var context

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(command.title).font(.headline)
            if command == .addTag {
                TagComposer(api: context.owner, taskID: model.taskID, allowsBlocked: model.allowsBlockedTag,
                            allowsWait: model.allowsWaitTag, clearsAfterAdding: false) { draft in
                    Task { await model.updateTag(.add(draft.input)) }
                }
            } else {
                ForEach(model.page?.tags ?? []) { entry in
                    let label = TaskTagCopy.label(kind: entry.tag.kind, title: entry.relatedTask?.title, statement: entry.tag.statement)
                    if command == .changeTag {
                        ForEach(model.changeTargets(for: entry.tag), id: \.self) { kind in
                            let title = TaskTagCopy.changeLabel(label, to: kind)
                            Button(title) {
                                Task { await model.updateTag(.change(entry.tag.id, revision: entry.tag.revision, kind: kind)) }
                            }.accessibilityLabel(title)
                        }
                    } else if let action = action(for: entry.tag) {
                        Button(label) { Task { await model.updateTag(action) } }.accessibilityLabel(label)
                    }
                }
            }
            if let failure = model.actionFailure { Text(verbatim: failure.text).foregroundStyle(Tokens.Tone.stop.foreground) }
            Button(TaskTagCopy.close) { model.tagCommand = nil }
                .keyboardShortcut(.cancelAction).accessibilityLabel(TaskTagCopy.close)
        }.disabled(model.isBusy).padding(20).frame(minWidth: 340)
    }

    private func action(for tag: TaskTag) -> OwnerTagAction? {
        switch command {
        case .removeTag: .remove(tag.id, revision: tag.revision)
        case .resolveTag: tag.blocksWork || tag.isWaiting ? .resolve(tag.id, revision: tag.revision) : nil
        default: nil
        }
    }
}
