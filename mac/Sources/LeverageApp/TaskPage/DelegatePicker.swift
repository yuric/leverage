import SwiftUI

struct DelegatePicker: View {
    @Bindable var model: TaskPageModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(ChatCopy.delegateTo.text).font(.headline)
            ForEach(model.delegateChoices, id: \.id) { seat in
                Button(seat.name) { Task { await model.changeDelegate(to: seat.id) } }
                    .accessibilityLabel(ChatCopy.delegateName.filled(["agent": seat.name]))
            }
            if model.canClearDelegate {
                Button(ChatCopy.clearDelegate.text) { Task { await model.changeDelegate(to: nil) } }
            }
            if let failure = model.actionFailure {
                Text(failure.text).foregroundStyle(Tokens.Tone.stop.foreground)
            }
            Button(NeedsYouCopy.goBack.text) { model.showsDelegatePicker = false }
                .keyboardShortcut(.cancelAction)
        }
        .padding(20)
        .frame(minWidth: 300)
        .disabled(model.isBusy)
        .interactiveDismissDisabled(model.isBusy)
    }
}
