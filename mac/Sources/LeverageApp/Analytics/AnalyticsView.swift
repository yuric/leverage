import LeverageKit
import MacInteractionKit
import SwiftUI

/// The Analytics section of the Rules tab (FR-155). Built with no
/// arguments; the shell puts its `ScreenContext` in the environment. A task
/// opens through the app's own navigation.
struct AnalyticsView: View {
    @Environment(ScreenContext.self) private var context
    @State private var box = ScreenModelBox<AnalyticsModel>()

    var body: some View {
        let model = box.model {
            AnalyticsModel(api: context.owner, openTask: { [navigator = context.navigator] in navigator.open(task: $0) })
        }
        AnalyticsContent(model: model, projects: context.paneProjects)
            .task { await model.load() }
    }
}

/// What the section draws from its model.
struct AnalyticsContent: View {
    let model: AnalyticsModel
    var projects: [Project] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: AnalyticsCopy.title.text)
                    .font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: AnalyticsCopy.hint.text)
                    .font(.system(size: Tokens.FontSize.body))
                    .foregroundStyle(Tokens.Palette.text2)
            }
            topRow
            status
            if let figures = model.figures, model.state != .signedOut {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if figures.isEmpty { note(AnalyticsCopy.empty.text) }
                        summary(figures.summary)
                        ForEach(figures.cards) { card in
                            AnalyticsCardView(card: card, perform: perform)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .spotlightSheet(isPresented: Binding(get: { model.list != nil }, set: { if !$0 { model.closeList() } })) {
            if let list = model.list {
                AnalyticsTaskListSheet(list: list, open: { model.open(task: $0) }, close: { model.closeList() })
            }
        }
    }

    private func perform(_ action: AnalyticsAction) {
        Task { await model.perform(action) }
    }

    private var topRow: some View {
        HStack(alignment: .center, spacing: 12) {
            Picker(selection: Binding(get: { model.period }, set: { period in
                Task { await model.choose(period: period) }
            })) {
                ForEach(AnalyticsModel.periods, id: \.self) { period in
                    Text(verbatim: AnalyticsCopy.period(period).text).tag(period)
                }
            } label: {
                Text(verbatim: AnalyticsCopy.periodLabel.text)
            }
            .fixedSize()
            .accessibilityLabel(AnalyticsCopy.periodLabel.text)
            .interactionID("analytics.period")

            Picker(selection: Binding(get: { model.project }, set: { project in
                Task { await model.choose(project: project) }
            })) {
                Text(verbatim: AnalyticsCopy.allProjects.text).tag(AnalyticsProjectFilter.all)
                ForEach(projects, id: \.id) { project in
                    Text(verbatim: project.name).tag(AnalyticsProjectFilter.project(project.id))
                }
                Text(verbatim: AnalyticsCopy.noProject.text).tag(AnalyticsProjectFilter.none)
            } label: {
                Text(verbatim: AnalyticsCopy.projectLabel.text)
            }
            .fixedSize()
            .accessibilityLabel(AnalyticsCopy.projectLabel.text)
            .interactionID("analytics.project")

            Spacer(minLength: 8)
            if let readAt = model.readAt {
                Text(verbatim: readAt)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
                    .monospacedDigit()
            }
            Button(AnalyticsCopy.refresh.text) { Task { await model.refresh() } }
                .disabled(model.isReading)
                .accessibilityHint(AnalyticsCopy.refreshHint.text)
                .interactionID("analytics.refresh")
        }
    }

    @ViewBuilder
    private var status: some View {
        switch model.state {
        case .loading:
            note(AnalyticsCopy.loading.text)
        case .signedOut:
            note(ShellCopy.transportUnauthenticated.text, tone: Tokens.Tone.stop.foreground)
        case .failed(let copy):
            HStack(spacing: 10) {
                note(copy.text, tone: Tokens.Tone.stop.foreground)
                Button(AnalyticsCopy.retry.text) { Task { await model.refresh() } }
            }
        case .loaded:
            EmptyView()
        }
    }

    private func summary(_ tiles: [AnalyticsTile]) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(tiles) { tile in
                AnalyticsTileView(tile: tile, perform: perform)
            }
        }
    }

    private func note(_ text: String, tone: Color = Tokens.Palette.text2) -> some View {
        Text(verbatim: text)
            .font(.system(size: Tokens.FontSize.body, weight: .medium))
            .foregroundStyle(tone)
    }
}

/// One of the four summary numbers. A number that counts tasks opens them.
struct AnalyticsTileView: View {
    let tile: AnalyticsTile
    let perform: (AnalyticsAction) -> Void

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: tile.label)
                .font(.system(size: Tokens.FontSize.small))
                .foregroundStyle(Tokens.Palette.text2)
            Text(verbatim: tile.value)
                .font(.system(size: 20, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Tokens.Palette.text)
            if let detail = tile.detail {
                Text(verbatim: detail)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Palette.surface, in: RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
                .strokeBorder(Tokens.Palette.line, lineWidth: 1))

        let spoken = AnalyticsCopy.lineValue.filled(["label": tile.label, "value": tile.value])
        if let action = tile.action {
            Button { perform(action) } label: { content.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(spoken)
                .accessibilityHint(AnalyticsCopy.showTasksHint.text)
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken)
        }
    }
}

/// One figure group: its title, how it counts, "Not recorded before" when
/// it applies, its chart, and its lines.
struct AnalyticsCardView: View {
    let card: AnalyticsCard
    let perform: (AnalyticsAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: card.title)
                .font(.system(size: Tokens.FontSize.head, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            small(card.counting)
            if let notRecorded = card.notRecordedBefore {
                Chip(text: notRecorded, tone: .wait)
            }
            ForEach(card.notes, id: \.self) { small($0) }
            if !card.split.isEmpty { AnalyticsSplitBar(parts: card.split) }
            if let chart = card.chart, !chart.bars.isEmpty { AnalyticsChartView(chart: chart) }
            ForEach(card.groups) { group in
                VStack(alignment: .leading, spacing: 4) {
                    if let title = group.title {
                        HStack(spacing: 6) {
                            Text(verbatim: title)
                                .font(.system(size: Tokens.FontSize.body, weight: .semibold))
                                .accessibilityAddTraits(.isHeader)
                            if let marker = group.marker { Chip(text: marker, tone: .plain) }
                        }
                        .padding(.top, 4)
                    }
                    if let note = group.note { small(note) }
                    ForEach(group.lines) { line in
                        AnalyticsLineView(line: line, perform: perform)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Palette.surface, in: RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
                .strokeBorder(Tokens.Palette.line, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private func small(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: Tokens.FontSize.small))
            .foregroundStyle(Tokens.Palette.text2)
    }
}

/// One line: a label and its figure. A line that counts tasks opens them; a
/// line about one task opens its page.
struct AnalyticsLineView: View {
    let line: AnalyticsLine
    let perform: (AnalyticsAction) -> Void

    var body: some View {
        let row = HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(verbatim: line.label)
                        .font(.system(size: Tokens.FontSize.body))
                        .foregroundStyle(line.action == nil ? Tokens.Palette.text : Tokens.Palette.primary)
                    if let marker = line.marker { Chip(text: marker, tone: .plain) }
                }
                if let detail = line.detail {
                    Text(verbatim: detail)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                }
            }
            Spacer(minLength: 8)
            Text(verbatim: line.value)
                .font(.system(size: Tokens.FontSize.body))
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        }

        let spoken = line.value.isEmpty
            ? [line.label, line.marker].compactMap { $0 }.joined(separator: ", ")
            : AnalyticsCopy.lineValue.filled([
                "label": [line.label, line.marker].compactMap { $0 }.joined(separator: ", "), "value": line.value,
            ])
        switch line.action {
        case .some(let action):
            Button { perform(action) } label: { row.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(spoken)
                .accessibilityHint(
                    { if case .task = action { AnalyticsCopy.openTaskHint.text } else { AnalyticsCopy.showTasksHint.text } }())
        case .none:
            row
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken)
        }
    }
}

/// One bar split into working, waiting and rule checks (FR-158).
struct AnalyticsSplitBar: View {
    let parts: [AnalyticsSplitPart]

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 2) {
                ForEach(parts) { part in
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Self.tone(part.id).background)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(Self.tone(part.id).foreground.opacity(0.5), lineWidth: 1))
                        .frame(width: max(2, proxy.size.width * part.share - 2))
                }
            }
        }
        .frame(height: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(parts.map { "\($0.label) \($0.share.formatted(.percent.precision(.fractionLength(0))))" }
            .joined(separator: ", "))
    }

    static func tone(_ stepClass: StepClass) -> Tokens.Tone {
        switch stepClass {
        case .working: .done
        case .waiting: .wait
        case .ruleCheck: .info
        }
    }
}

/// A chart by day or week: bars, and for throughput the lines of tasks
/// added and cancelled (FR-157, FR-164). Each bar is read on its own.
struct AnalyticsChartView: View {
    let chart: AnalyticsChart

    var body: some View {
        let top = max(1, chart.bars.map { max($0.value, $0.lines.max() ?? 0) }.max() ?? 1)
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: chart.title)
                .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                .foregroundStyle(Tokens.Palette.text2)
            GeometryReader { proxy in
                let width = proxy.size.width / CGFloat(max(1, chart.bars.count))
                ZStack(alignment: .bottomLeading) {
                    HStack(alignment: .bottom, spacing: 0) {
                        ForEach(chart.bars) { bar in
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(Tokens.Palette.primary)
                                .frame(width: min(28, max(1, width * 0.7)), height: max(1, proxy.size.height * bar.value / top))
                                .frame(width: width, alignment: .bottom)
                                .accessibilityElement()
                                .accessibilityLabel(bar.spoken)
                        }
                    }
                    ForEach(0..<(chart.bars.first?.lines.count ?? 0), id: \.self) { index in
                        Path { path in
                            for (position, bar) in chart.bars.enumerated() where index < bar.lines.count {
                                let point = CGPoint(
                                    x: width * (CGFloat(position) + 0.5),
                                    y: proxy.size.height * (1 - bar.lines[index] / top))
                                if position == 0 { path.move(to: point) } else { path.addLine(to: point) }
                            }
                        }
                        .stroke(
                            index == 0 ? Tokens.Palette.ok : Tokens.Tone.stop.foreground,
                            style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .accessibilityHidden(true)
                    }
                }
            }
            .frame(height: 90)
            HStack {
                if let first = chart.bars.first { axis(first.label) }
                Spacer()
                if chart.bars.count > 1, let last = chart.bars.last { axis(last.label) }
            }
            .accessibilityHidden(true)
            if let legend = chart.legend {
                Text(verbatim: legend)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(chart.title)
    }

    private func axis(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: Tokens.FontSize.badge))
            .foregroundStyle(Tokens.Palette.text2)
    }
}

/// The tasks behind one figure (FR-169); each opens its task page.
struct AnalyticsTaskListSheet: View {
    let list: AnalyticsModel.TaskList
    let open: (UUID) -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: list.drill.title)
                .font(.system(size: 20, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            switch list.state {
            case .loading:
                note(AnalyticsCopy.listLoading.text)
            case .failed(let copy):
                note(copy.text, tone: Tokens.Tone.stop.foreground)
            case .loaded:
                if let total = list.total { note(total) }
                if list.rows.isEmpty {
                    note(AnalyticsCopy.listEmpty.text)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(list.rows) { row in
                                Button { open(row.id) } label: { rowView(row).contentShape(Rectangle()) }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(
                                        [row.title, row.state, row.measure].compactMap { $0 }.joined(separator: ", "))
                                    .accessibilityHint(AnalyticsCopy.openTaskHint.text)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            HStack {
                Spacer()
                Button(AnalyticsCopy.close.text, action: close)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(Tokens.Spacing.sheet)
        .frame(width: 480, height: 460, alignment: .topLeading)
    }

    private func rowView(_ row: AnalyticsModel.TaskList.Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: row.title)
                .font(.system(size: Tokens.FontSize.body))
                .foregroundStyle(Tokens.Palette.primary)
            Chip(text: row.state, tone: .plain)
            Spacer(minLength: 8)
            if let measure = row.measure {
                Text(verbatim: measure)
                    .font(.system(size: Tokens.FontSize.body))
                    .monospacedDigit()
            }
        }
        .padding(8)
        .background(Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous))
    }

    private func note(_ text: String, tone: Color = Tokens.Palette.text2) -> some View {
        Text(verbatim: text)
            .font(.system(size: Tokens.FontSize.body))
            .foregroundStyle(tone)
    }
}
