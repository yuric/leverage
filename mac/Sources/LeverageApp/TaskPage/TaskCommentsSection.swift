import Foundation
import LeverageKit
import SwiftUI

struct TaskCommentsSection: View {
    @Bindable var model: TaskPageModel

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            let entries = model.thread
            if entries.isEmpty {
                Text(TaskPageCopy.emptyComments.text)
                    .font(.system(size: Tokens.FontSize.body))
                    .foregroundStyle(Tokens.Palette.text2)
            }
            ForEach(entries) { entry in
                row(entry)
            }
            if model.showsCommentComposer {
                composer(
                    text: $model.commentText, placeholder: .writeComment,
                    label: TaskPageCopy.writeComment.text, button: .addComment,
                    canSend: model.canAddComment, error: model.isCommentTooLong
                        ? TaskPageCopy.commentTooLong.filled(["limit": AddCommentRequest.textLimit.formatted()])
                        : model.failure(for: .comment)?.text
                ) {
                    await model.addComment()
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
            if let error {
                Text(verbatim: error)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Tone.stop.foreground)
            }
            Button(button.text) { Task { await send() } }
                .disabled(!canSend)
        }
    }
}
