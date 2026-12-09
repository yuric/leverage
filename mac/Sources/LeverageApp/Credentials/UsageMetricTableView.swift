import Foundation
import LeverageKit
import SwiftUI

/// Color threshold for Option C usage bars, percentages, and status dots.
enum UsageTone: Equatable, Sendable {
    case ok, warn, stop

    init(percent: Double) {
        let clamped = UsageMetricRow.clampPercent(percent)
        if clamped >= 95 { self = .stop }
        else if clamped >= 75 { self = .warn }
        else { self = .ok }
    }

    var barColor: Color {
        switch self {
        case .ok: Tokens.Palette.ok
        case .warn: Tokens.Palette.waitBar
        case .stop: Tokens.Palette.stopBar
        }
    }

    var percentColor: Color {
        switch self {
        case .ok: Tokens.Palette.text
        case .warn: Tokens.Tone.wait.foreground
        case .stop: Tokens.Tone.stop.foreground
        }
    }

    var dotColor: Color {
        switch self {
        case .ok: Tokens.Palette.ok
        case .warn: Tokens.Palette.waitBar
        case .stop: Tokens.Palette.stopBar
        }
    }
}

/// One row of the Option C inline metric table.
struct UsageMetricRow: Identifiable, Equatable, Sendable {
    let id: Int
    let label: String
    let clampedPercent: Double
    let percentText: String
    let resetText: String?
    let isPerModel: Bool
    let tone: UsageTone
    let accessibilityValue: String

    init(id: Int, figure: Figure, rawPercent: Double, clock: ResetClock) {
        self.id = id
        self.label = Self.displayLabel(for: figure)
        let clamped = Self.clampPercent(rawPercent)
        self.clampedPercent = clamped
        self.percentText = (clamped / 100).formatted(
            .percent.precision(.fractionLength(0...1)).locale(clock.locale))
        self.resetText = figure.resetAt.map { ResetTime.compactText(for: $0, clock: clock) }
        self.isPerModel = figure.window == .perModel
        self.tone = UsageTone(percent: clamped)
        if let resetAt = figure.resetAt {
            self.accessibilityValue = CredentialsCopy.metricAccessibilityReset.filled([
                "percent": self.percentText,
                "time": ResetTime.text(for: resetAt, clock: clock),
            ])
        } else {
            self.accessibilityValue = CredentialsCopy.percentUsed.filled(["percent": self.percentText])
        }
    }

    /// Safely clamps any numeric input (including NaN or infinity) to `0...100`.
    static func clampPercent(_ value: Double) -> Double {
        guard value.isFinite else {
            if value.isNaN { return 0 }
            return value > 0 ? 100 : 0
        }
        return min(max(value, 0), 100)
    }

    static func displayLabel(for figure: Figure) -> String {
        switch figure.window {
        case .weekly:
            let trimmed = figure.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "Weekly window" || trimmed == "Weekly" || trimmed == "Week" {
                return CredentialsCopy.metricWeekly.text
            }
            return figure.label
        case .fiveHour:
            let trimmed = figure.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "5-hour window" || trimmed == "5-hour" {
                return CredentialsCopy.metricFiveHour.text
            }
            return figure.label
        case .perModel, .spend, nil:
            return figure.label
        }
    }
}

/// Option C inline 4-column metric table: Label · Progress Bar · Tabular % · Reset Time.
struct UsageMetricTableView: View {
    let primaryMetrics: [UsageMetricRow]
    let perModelMetrics: [UsageMetricRow]

    private var hasResetColumn: Bool {
        primaryMetrics.contains { $0.resetText != nil } || perModelMetrics.contains { $0.resetText != nil }
    }

    var body: some View {
        let showReset = hasResetColumn
        VStack(alignment: .leading, spacing: 6) {
            ForEach(primaryMetrics) { metric in
                metricRow(metric, showReset: showReset)
            }
            if !primaryMetrics.isEmpty && !perModelMetrics.isEmpty {
                Rectangle()
                    .fill(Tokens.Palette.lineSoft)
                    .frame(height: 1)
                    .padding(.vertical, 2)
            }
            ForEach(perModelMetrics) { metric in
                metricRow(metric, showReset: showReset)
            }
        }
    }

    private func metricRow(_ metric: UsageMetricRow, showReset: Bool) -> some View {
        let barHeight: CGFloat = metric.isPerModel ? 3 : 4
        return HStack(spacing: 10) {
            labelColumn(metric)
            progressBar(metric, height: barHeight)
            Text(verbatim: metric.percentText)
                .font(.system(size: metric.isPerModel ? 11.2 : 12, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(metric.tone.percentColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 40, alignment: .trailing)
            if showReset {
                Text(verbatim: metric.resetText ?? "")
                    .font(.system(size: 11))
                    .foregroundStyle(Tokens.Palette.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(width: 96, alignment: .trailing)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(metric.label)
        .accessibilityValue(metric.accessibilityValue)
    }

    @ViewBuilder
    private func labelColumn(_ metric: UsageMetricRow) -> some View {
        if metric.isPerModel {
            Text(verbatim: metric.label)
                .font(.system(size: 11.2, weight: .regular))
                .foregroundStyle(Tokens.Palette.muted)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, 8)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Tokens.Palette.line)
                        .frame(width: 1.5)
                        .padding(.leading, 1)
                        .padding(.vertical, 2)
                }
                .frame(width: 102, alignment: .leading)
        } else {
            Text(verbatim: metric.label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Tokens.Palette.text2)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 102, alignment: .leading)
        }
    }

    private func progressBar(_ metric: UsageMetricRow, height: CGFloat) -> some View {
        let fraction = metric.clampedPercent / 100
        return Capsule()
            .fill(Tokens.Palette.track)
            .frame(height: height)
            .frame(minWidth: 60, maxWidth: .infinity)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule()
                        .fill(metric.tone.barColor)
                        .frame(width: max(0, proxy.size.width * fraction), height: height)
                }
            }
            .clipShape(Capsule())
    }
}

/// Compact wrapping strip for non-limit `.activity`, `.allowance`, and percent-less `.limit` figures.
struct SecondaryFiguresStrip: View {
    let figures: [FigureTile.Content]

    var body: some View {
        WrappingStripLayout(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(figures.indices, id: \.self) { index in
                figureChip(figures[index])
            }
        }
    }

    private func figureChip(_ content: FigureTile.Content) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: content.label)
                .font(.system(size: 11))
                .foregroundStyle(Tokens.Palette.muted)
            if let value = content.value {
                Text(verbatim: value)
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Tokens.Palette.text2)
            }
            if let reset = content.resetLine {
                Text(verbatim: reset)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Tokens.Palette.muted)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.chip, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Tokens.Radius.chip, style: .continuous)
                .strokeBorder(Tokens.Palette.lineSoft, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

private struct WrappingStripLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += lineHeight + verticalSpacing
                lineHeight = 0
            }
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: proposal.width ?? usedWidth, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + verticalSpacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
            x += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
