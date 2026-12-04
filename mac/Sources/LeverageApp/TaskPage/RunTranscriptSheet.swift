import LeverageKit
import SwiftUI

/// The sheet that shows one run's transcript (FR-204). Presented by the task
/// page while `TaskPageModel.transcript` is set.
struct RunTranscriptSheet: View {
    @Bindable var model: RunTranscriptModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: model.title)
                .font(.system(size: 20, weight: .semibold))
            Text(verbatim: model.stateLine)
                .font(.system(size: Tokens.FontSize.body))
                .foregroundStyle(Tokens.Palette.text2)
            if let thread = model.threadLine {
                Text(verbatim: thread)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
                    .textSelection(.enabled)
            }
            content
            HStack {
                Spacer(minLength: 0)
                Button(RunTranscriptCopy.close.text, action: close)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(Tokens.Spacing.sheet)
        .frame(width: 640, height: 520)
        .background(Tokens.Palette.sheet)
        .task { await model.load() }
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(RunTranscriptCopy.loading.text)
                    .font(.system(size: Tokens.FontSize.body))
                    .foregroundStyle(Tokens.Palette.text2)
            }
            Spacer(minLength: 0)
        case .failed(let copy):
            Text(verbatim: copy.text)
                .font(.system(size: Tokens.FontSize.body, weight: .medium))
                .foregroundStyle(Tokens.Tone.stop.foreground)
            Button(ShellCopy.tryAgain.text) { Task { await model.load() } }
            Spacer(minLength: 0)
        case .loaded:
            if model.rows.isEmpty {
                Text(RunTranscriptCopy.noEntries.text)
                    .font(.system(size: Tokens.FontSize.body))
                    .foregroundStyle(Tokens.Palette.text2)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(model.rows) { row in entry(row) }
                    }
                }
            }
        }
    }

    private func entry(_ row: TranscriptRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: row.kind)
                    .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                if row.isCut {
                    Text(RunTranscriptCopy.cut.text)
                        .font(.system(size: Tokens.FontSize.small))
                }
            }
            .foregroundStyle(Tokens.Palette.text2)
            Text(verbatim: row.text)
                .font(.system(size: Tokens.FontSize.small, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.control))
        }
        .accessibilityElement(children: .contain)
    }
}
