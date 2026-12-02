import Foundation
import LeverageKit
import SwiftUI

struct TaskCommentsSection: View {
    @Bindable var model: TaskPageModel
    @Environment(ScreenContext.self) private var context: ScreenContext?

    static let composerID = "task-comment-composer"

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            let entries = model.thread
            if entries.isEmpty {
                Text(TaskPageCopy.emptyComments.text)
                    .font(.system(size: Tokens.FontSize.body))
                    .foregroundStyle(Tokens.Palette.text2)
            }
            ForEach(entries) { entry in
                row(entry).id(entry.id)
            }
            if model.showsCommentComposer {
                if let context {
                    VStack(alignment: .leading, spacing: 6) {
                        MentionComposer(draft: $model.commentDraft, api: context.owner,
                                        placeholder: TaskPageCopy.writeComment.text, allowsMentions: model.canMentionInComment,
                                        askingAnotherThan: $model.commentAskingAnotherThan)
                        if let commentFailure { failureLine(commentFailure) }
                        Button(TaskPageCopy.addComment.text) { Task { await model.addComment() } }
                            .disabled(!model.canAddComment)
                    }.id(Self.composerID)
                } else {
                    composer(
                        text: $model.commentText, placeholder: .writeComment,
                        label: TaskPageCopy.writeComment.text, button: .addComment,
                        canSend: model.canAddComment, error: commentFailure
                    ) {
                        await model.addComment()
                    }
                }
            }
        }
    }

    private func row(_ entry: TaskThreadEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(verbatim: attribution(for: entry))
                    .fontWeight(.semibold)
                Text(entry.at.formatted(date: .abbreviated, time: .shortened))
            }
            .font(.system(size: Tokens.FontSize.small))
            .foregroundStyle(Tokens.Palette.text2)
            .accessibilityElement(children: .combine)

            if let question = entry.questionText {
                Text(TaskPageCopy.inReplyTo.filled(["question": question]))
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
                    .lineLimit(2)
            }
            Text(verbatim: entry.text)
                .font(.system(size: Tokens.FontSize.body))
                .textSelection(.enabled)

            let mentions = model.mentions(for: entry)
            if !mentions.isEmpty {
                TimelineView(.periodic(from: .now, by: 10)) { clock in
                    ForEach(mentions, id: \.id) { status in
                        MentionStatusRow(
                            display: MentionDisplay(status: status, now: clock.date, name: model.mentionedName(status.seatID)),
                            disabled: model.isBusy, askAnother: {
                                model.commentAskingAnotherThan = status.seatID
                            }, askAgain: {
                                Task { await model.updateMention(status.id, rearm: true) }
                            }, withdraw: {
                                Task { await model.updateMention(status.id, rearm: false) }
                            })
                        if let error = model.failure(for: .mention(status.id)) { failureLine(error.text) }
                    }
                }
            }

            if case .question(let id) = entry.id, model.isWaitingForAnswer(id) {
                Text(TaskPageCopy.waitingForAnswer.text)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
                composer(
                    text: Binding(
                        get: { model.answerTexts[id, default: ""] },
                        set: { model.answerTexts[id] = $0 }),
                    placeholder: .writeAnswer, label: TaskPageCopy.answerQuestion.filled(["question": entry.text]),
                    button: .sendAnswer, canSend: model.canAnswer(id), error: model.failure(for: .answer(id))?.text
                ) {
                    await model.answer(id)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.control))
        .accessibilityElement(children: .contain)
    }

    private var commentFailure: String? {
        if model.isCommentTooLong {
            return TaskPageCopy.commentTooLong.filled(["limit": AddCommentRequest.textLimit.formatted()])
        }
        return model.failure(for: .comment)?.text
    }

    private func failureLine(_ error: String) -> some View {
        Text(verbatim: error)
            .font(.system(size: Tokens.FontSize.small))
            .foregroundStyle(Tokens.Tone.stop.foreground)
    }

    private func attribution(for entry: TaskThreadEntry) -> String {
        switch entry.id {
        case .comment:
            entry.author ?? TaskPageCopy.anAgent.text
        case .question:
            TaskPageCopy.askedBy.filled(["name": entry.author ?? TaskPageCopy.anAgent.text])
        case .answer:
            entry.author.map { TaskPageCopy.answeredBy.filled(["name": $0]) } ?? TaskPageCopy.answer.text
        }
    }

    private func composer(
        text: Binding<String>, placeholder: TaskPageCopy, label: String, button: TaskPageCopy,
        canSend: Bool, error: String?, send: @escaping () async -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(placeholder.text, text: text, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...8)
                .accessibilityLabel(Text(verbatim: label))
            if let error { failureLine(error) }
            Button(button.text) { Task { await send() } }
                .disabled(!canSend)
        }
    }
}
