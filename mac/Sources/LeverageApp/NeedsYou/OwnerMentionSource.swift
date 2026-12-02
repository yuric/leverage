import LeverageKit
import SwiftUI

struct OwnerMentionSource: View {
    let entry: OwnerMentionEntry
    @Environment(ScreenContext.self) private var context: ScreenContext?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                sourceLink
                Text(entry.openedAt.formatted(date: .abbreviated, time: .shortened))
                    .foregroundStyle(Tokens.Palette.text2)
            }.font(.callout)
            Text(verbatim: entry.text).textSelection(.enabled)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.control))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var sourceLink: some View {
        let title: ChatCopy = entry.source == .chat ? .chatSource : .taskSource
        if let context {
            Button(title.text) {
                context.needsYou.dismissSolution()
                if entry.source == .chat {
                    context.navigator.open(chatMessage: entry.sourceID)
                } else if let task = entry.taskID {
                    context.navigator.open(task: task, commentID: entry.sourceID)
                }
            }.buttonStyle(.link)
        } else {
            Text(title.text)
        }
    }
}
