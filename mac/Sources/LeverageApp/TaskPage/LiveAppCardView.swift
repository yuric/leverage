import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import LeverageKit
import SwiftUI

/// A QR code of the live app's address, so the owner can open it on a phone
/// (FR-181). Dark modules on white whatever the appearance, which every
/// camera reads.
enum LiveAppQRCode {
    static func image(for text: String, scale: CGFloat = 8) -> NSImage? {
        guard !text.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: scale, y: scale)),
              let cgImage = CIContext(options: [.useSoftwareRenderer: true]).createCGImage(output, from: output.extent)
        else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: output.extent.width, height: output.extent.height))
    }
}

/// The Live app card on the task page (FR-181): what the app's deploy is
/// doing or why it stopped, and the choices of that state.
struct LiveAppCardView: View {
    @Bindable var model: LiveAppCardModel

    var body: some View {
        if let card = model.card {
            content(card)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
                .accessibilityElement(children: .contain)
                .accessibilityLabel(LiveAppCopy.title.text)
                // The dialog hands its buttons the Remove app captured at the
                // click: its dismissal clears model.removal before the
                // button's action runs, so the button sends its own copy.
                .spotlightConfirmationDialog(
                    LiveAppCopy.removeQuestion.text,
                    isPresented: Binding(get: { model.isConfirmingRemove }, set: { if !$0 { model.dismissRemove() } }),
                    titleVisibility: .visible,
                    presenting: model.removal
                ) { removal in
                    Button(LiveAppCopy.removeApp.text, role: .destructive) { Task { await model.confirmRemove(removal) } }
                    Button(LiveAppCopy.keepApp.text, role: .cancel) { model.dismissRemove() }
                } message: { _ in
                    Text(LiveAppCopy.removeExplanation.text)
                }
                .spotlightSheet(isPresented: Binding(
                    get: { model.renaming != nil }, set: { if !$0 { model.dismissRename() } })
                ) {
                    LiveAppRenameSheet(model: model)
                }
                .spotlightSheet(isPresented: Binding(
                    get: { model.rework != nil }, set: { if !$0 { model.dismissRework() } })
                ) {
                    LiveAppReworkSheet(model: model)
                }
        }
    }

    @ViewBuilder
    private func content(_ card: LiveAppCard) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(LiveAppCopy.title.text)
                    .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                    .foregroundStyle(Tokens.Palette.text2)
                Spacer(minLength: 8)
                // Only a step on its way counts its time, once a second.
                if !card.steps.isEmpty {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        if let elapsed = card.elapsed(now: context.date) {
                            Text(verbatim: elapsed)
                                .font(.system(size: Tokens.FontSize.small).monospacedDigit())
                                .foregroundStyle(Tokens.Palette.text2)
                                .accessibilityLabel(LiveAppCopy.elapsedLabel.filled(["time": elapsed]))
                        }
                    }
                }
            }
            Text(verbatim: card.headline)
                .font(.system(size: Tokens.FontSize.body, weight: .semibold))
                .foregroundStyle(card.isProblem ? Tokens.Tone.stop.foreground : Tokens.Palette.text)
                .fixedSize(horizontal: false, vertical: true)
            if !card.steps.isEmpty { checklist(card.steps) }
            if let digest = card.digest { digestRow(digest) }
            if let details = card.details, let address = details.address {
                liveRow(card, address: address, shared: details.shared)
            } else {
                buttons(card, shared: card.shared)
            }
            if let failure = model.failureLine {
                Text(verbatim: failure)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Tone.stop.foreground)
            }
        }
    }

    private func checklist(_ rows: [LiveAppStepRow]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(rows) { row in
                HStack(spacing: 8) {
                    Image(systemName: symbol(row.progress))
                        .foregroundStyle(row.progress == .done ? Tokens.Palette.ok : Tokens.Palette.text2)
                        .frame(width: 16)
                    Text(verbatim: row.name)
                        .font(.system(size: Tokens.FontSize.body, weight: row.progress == .current ? .semibold : .regular))
                        .foregroundStyle(row.progress == .notYet ? Tokens.Palette.text2 : Tokens.Palette.text)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(row.accessibilityLabel)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(LiveAppCopy.checklistLabel.text)
    }

    private func symbol(_ progress: LiveAppStepRow.Progress) -> String {
        switch progress {
        case .done: "checkmark.circle.fill"
        case .current: "circle.dotted"
        case .notYet: "circle"
        }
    }

    private func digestRow(_ digest: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(LiveAppCopy.digestLabel.text)
                .font(.system(size: Tokens.FontSize.small))
                .foregroundStyle(Tokens.Palette.text2)
            Text(verbatim: digest)
                .font(.system(size: Tokens.FontSize.small, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    private func liveRow(_ card: LiveAppCard, address: URL, shared: Bool) -> some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(LiveAppCopy.addressLabel.text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                    Text(verbatim: address.absoluteString)
                        .font(.system(size: Tokens.FontSize.body))
                        .textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
                buttons(card, shared: shared)
            }
            Spacer(minLength: 0)
            if let image = LiveAppQRCode.image(for: address.absoluteString) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 96, height: 96)
                    .padding(6)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: Tokens.Radius.control))
                    .accessibilityLabel(LiveAppCopy.qrLabel.text)
            }
        }
    }

    @ViewBuilder
    private func buttons(_ card: LiveAppCard, shared: Bool) -> some View {
        let buttons = card.buttons
        if !buttons.isEmpty {
            HStack(spacing: 10) {
                ForEach(buttons.filter { $0 != .shareOn && $0 != .shareOff }, id: \.self) { button in
                    commandButton(button, on: card, shared: shared)
                }
                if buttons.contains(.shareOn) || buttons.contains(.shareOff) {
                    Toggle(isOn: Binding(
                        get: { shared },
                        set: { on in Task { await model.perform(on ? .shareOn : .shareOff, on: card) } })
                    ) {
                        Text(LiveAppWords.label(.shareOn, shared: shared))
                    }
                    .toggleStyle(.switch)
                    .disabled(model.isBusy)
                    .accessibilityLabel(LiveAppWords.accessibilityLabel(shared ? .shareOff : .shareOn, shared: shared))
                }
            }
        }
    }

    @ViewBuilder
    private func commandButton(_ button: LiveAppButton, on card: LiveAppCard, shared: Bool) -> some View {
        let label = LiveAppWords.label(button, shared: shared)
        // The card this button was drawn from, captured at the click.
        let base = Button(role: button == .removeApp ? .destructive : nil) {
            Task { await model.perform(button, on: card) }
        } label: {
            Text(verbatim: label)
        }
        .disabled(model.isBusy)
        .accessibilityLabel(LiveAppWords.accessibilityLabel(button, shared: shared))
        if button == .approveDeploy || (button == .tryAgain) {
            base.buttonStyle(.borderedProminent)
        } else {
            base
        }
    }
}

/// Return for rework from the card: Needs you's criteria selector for the
/// same choice, prefilled with the recommended criteria, for the item the
/// owner clicked on.
private struct LiveAppReworkSheet: View {
    @Bindable var model: LiveAppCardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(LiveAppCopy.returnForRework.text).font(.headline)
            ReworkCriteriaToggles(selection: Binding(
                get: { model.rework?.selection ?? ReworkSelection(criteria: [], selected: []) },
                set: { model.rework?.selection = $0 }))
            HStack {
                Spacer()
                Button(NeedsYouCopy.goBack.text) { model.dismissRework() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(NeedsYouCopy.goBack.text)
                Button(LiveAppCopy.returnForRework.text) { Task { await model.confirmRework() } }
                    .accessibilityLabel(LiveAppCopy.returnForReworkHint.text)
            }
        }
        .disabled(model.isBusy)
        .padding(20)
        .frame(width: 420)
    }
}

/// Rename from the card (FR-205, HA-28): the prefix of the new name, the
/// address it gives, and what happens to the old one.
private struct LiveAppRenameSheet: View {
    @Bindable var model: LiveAppCardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(LiveAppCopy.renameQuestion.text).font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text(LiveAppCopy.renameNameLabel.text)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
                TextField(LiveAppCopy.renameNameHint.text, text: $model.renamePrefix)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(LiveAppCopy.renameNameLabel.text)
                    .onSubmit { Task { await model.confirmRename() } }
                if let problem = model.renameProblem, !model.renamePrefix.isEmpty {
                    Text(verbatim: problem)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Tone.stop.foreground)
                }
            }
            if let preview = model.renamePreview {
                VStack(alignment: .leading, spacing: 3) {
                    Text(LiveAppCopy.renameAddressLabel.text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                    Text(verbatim: preview)
                        .font(.system(size: Tokens.FontSize.body))
                        .textSelection(.enabled)
                    Text(LiveAppCopy.renameAddressNote.text)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                }
                .accessibilityElement(children: .combine)
            }
            Text(LiveAppCopy.renameWarning.text)
                .font(.system(size: Tokens.FontSize.body))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(LiveAppCopy.renameCancel.text) { model.dismissRename() }
                    .keyboardShortcut(.cancelAction)
                Button(LiveAppCopy.renameConfirm.text) { Task { await model.confirmRename() } }
                    .disabled(model.renameProblem != nil)
                    .accessibilityLabel(LiveAppCopy.renameConfirm.text)
            }
        }
        .disabled(model.isBusy)
        .padding(20)
        .frame(width: 440)
    }
}
