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
                        ForEach(row.commitSummaries.indices, id: \.self) { index in
                            CommitSummaryView(summary: row.commitSummaries[index],
                                              position: index + 1, count: row.commitSummaries.count)
                        }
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

private struct CommitSummaryView: View {
    let summary: CommitSummaryDisplay
    let position: Int
    let count: Int
    @State private var copied = false

    private var heading: String {
        count == 1 ? RunTranscriptCopy.readyToCommit.text : RunTranscriptCopy.numberedSummary.filled([
            "number": String(position), "count": String(count),
        ])
    }

    var body: some View {
        DisclosureGroup(heading) {
            VStack(alignment: .leading, spacing: 8) {
                Text(RunTranscriptCopy.files.text).bold()
                Text(RunTranscriptCopy.filesNotice.text).foregroundStyle(Tokens.Palette.text2)
                if !summary.incomplete.isEmpty {
                    Text(RunTranscriptCopy.incomplete.text).foregroundStyle(Tokens.Tone.wait.foreground)
                    Text(verbatim: summary.incomplete)
                }
                Text(verbatim: summary.files).monospaced()
                if !summary.checks.isEmpty {
                    Text(RunTranscriptCopy.checks.text).bold()
                    Text(RunTranscriptCopy.checksNotice.text).foregroundStyle(Tokens.Palette.text2)
                    Text(verbatim: summary.checks).monospaced()
                }
                Text(RunTranscriptCopy.evidence.text).bold()
                Text(verbatim: summary.evidence)
                Text(RunTranscriptCopy.suggestedMessage.text).bold()
                Text(verbatim: summary.message).monospaced()
                Text(RunTranscriptCopy.messageHint.text).foregroundStyle(Tokens.Palette.text2)
                Button((copied ? RunTranscriptCopy.copied : .copyMessage).text) {
                    copied = summary.copyMessage()
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
        .padding(.top, 6)
    }
}
