import SwiftUI

/// Workspace chat on the Agents floor. Selection of a seat never enters
/// this view. Only the Chat tab follows the conversation.
struct FloatingChat: View {
    let context: ScreenContext
    @State private var didEdit = false

    private var unlocked: Bool { context.subscription.entitlements.isEnabled(.chat) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if unlocked {
                // Keep a failed send visible even when only Open Chat fits.
                if let failure = context.chat.commandFailure {
                    Text(verbatim: failure.text)
                        .foregroundStyle(Tokens.Tone.stop.foreground)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ViewThatFits {
                    VStack(alignment: .leading, spacing: 8) {
                        header
                        ChatComposer(model: context.chat, context: context, askingAnotherThan: .constant(nil),
                                     inline: true, searchesEnabled: didEdit)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    header
                    openChat
                }
                // Restoring an unfinished @ or # query on a layout change
                // must not start a lookup until the owner edits the field.
                .onChange(of: context.chat.draft.text) { didEdit = true }
            } else {
                openChat
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glass(.nav, radius: Tokens.Radius.window)
        .frame(maxWidth: 880)
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Label(ChatCopy.notice.text, systemImage: "person.3.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(Tokens.Palette.text)
                .fixedSize()
                .accessibilitySortPriority(1)
            Spacer(minLength: 0)
            openChat
        }
    }

    private var openChat: some View {
        Button {
            context.navigator.show(.chat)
        } label: {
            Label(ChatCopy.openChat.text, systemImage: unlocked ? "arrow.up.right" : "lock")
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .accessibilityLabel(ChatCopy.openChat.text)
    }
}
