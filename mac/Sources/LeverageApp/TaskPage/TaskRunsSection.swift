import LeverageKit
import SwiftUI

/// The Runs list above the Activity log (FR-204): one row for each run, with
/// how it ended and what its transcript holds.
struct TaskRunsSection: View {
    let rows: [RunRow]
    let open: (TaskRun) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(RunTranscriptCopy.runs.text)
                .font(.system(size: Tokens.FontSize.body, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.title).font(.system(size: Tokens.FontSize.body))
                        Text(verbatim: row.ending)
                            .font(.system(size: Tokens.FontSize.small))
                            .foregroundStyle(Tokens.Palette.text2)
                        Text(verbatim: row.transcriptText)
                            .font(.system(size: Tokens.FontSize.small))
                            .foregroundStyle(Tokens.Palette.text2)
                    }
                    Spacer(minLength: 0)
                    TranscriptButton(run: row.run, open: open)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.control))
                .accessibilityElement(children: .contain)
            }
        }
    }
}

/// The "Transcript" button of a run, in the Runs list and beside a log entry.
struct TranscriptButton: View {
    let run: TaskRun
    let open: (TaskRun) -> Void

    var body: some View {
        Button(RunTranscriptCopy.transcript.text) { open(run) }
            .accessibilityLabel(RunTranscriptCopy.transcriptButtonLabel.filled(["number": String(run.position)]))
    }
}
