import LeverageKit
import SwiftUI

struct AgentFloorContent: View {
    let floor: AgentFloorModel
    let roster: RosterModel
    let needsYou: NeedsYouModel
    var selectedSeatID: UUID?
    let connect: () -> Void
    let openCredentials: () -> Void
    let openTask: (UUID) -> Void
    let openItem: (UUID) -> Void
    var didRevealAgent: (UUID) -> Void = { _ in }
    /// How many agents there are and the plan's count, while the roster is over it (FR-194).
    var overPlanCount: PlanOverCount?

    @State private var showsDisabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                notice
                if let overPlanCount {
                    OverPlanCountNote(feature: .agents, over: overPlanCount)
                }
                Spacer(minLength: 0)
                Button(AgentsCopy.connect.text, action: connect)
                    .buttonStyle(PrimaryButtonStyle())
                    .accessibilityLabel(AgentsCopy.connect.text)
                    .spotlightAnchor(.connectAgent)
            }
            if let snapshot = floor.floor {
                cards(snapshot)
            }
        }
        .spotlightConfirmationDialog(
            roster.pendingRemoval?.title ?? "", isPresented: removing, titleVisibility: .visible
        ) {
            Button(AgentsCopy.removeConfirm.text, role: .destructive) { Task { await roster.confirmRemoval() } }
            if roster.pendingRemoval?.addedLine != nil {
                Button(AgentsCopy.removeWithAdded.text, role: .destructive) {
                    Task { await roster.confirmRemoval(includingAdded: true) }
                }
            }
            Button(AgentsCopy.cancel.text, role: .cancel) { roster.cancelRemoval() }
        } message: {
            Text(verbatim: [roster.pendingRemoval?.message, roster.pendingRemoval?.addedLine]
                .compactMap { $0 }.joined(separator: "\n\n"))
        }
    }

    private var removing: Binding<Bool> {
        Binding(
            get: { roster.pendingRemoval != nil },
            set: { if !$0 { roster.cancelRemoval() } })
    }

    @ViewBuilder
    private var notice: some View {
        switch floor.state {
        case .loading:
            Text(AgentsCopy.loading.text)
                .foregroundStyle(Tokens.Palette.text2)
        case .signedOut:
            Text(ShellCopy.transportUnauthenticated.text)
                .foregroundStyle(Tokens.Tone.stop.foreground)
        case .failed(let copy):
            Text(copy.text)
                .foregroundStyle(Tokens.Tone.stop.foreground)
        case .loaded:
            if let summary = floor.summary {
                Text(verbatim: summary)
                    .font(.system(size: Tokens.FontSize.small, weight: .medium))
                    .foregroundStyle(Tokens.Palette.text2)
            }
        }
    }

    private func cards(_ snapshot: AgentFloor) -> some View {
        let disabledSelection = selectedSeatID.flatMap { id in snapshot.disabledSeats.contains { $0.id == id } ? id : nil }
        let enabledSelection = selectedSeatID.flatMap { id in snapshot.cards.contains { $0.id == id } ? id : nil }
        let scrollTarget = enabledSelection ?? (showsDisabled ? disabledSelection : nil)

        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if snapshot.cards.isEmpty {
                        if snapshot.disabledSeats.isEmpty {
                            Text(AgentsCopy.empty.text).foregroundStyle(Tokens.Palette.text2)
                            Button(AgentsCopy.addLogin.text, action: openCredentials)
                                .accessibilityLabel(AgentsCopy.addLogin.text)
                        } else {
                            Text(AgentsCopy.noEnabledAgents.text).foregroundStyle(Tokens.Palette.text2)
                        }
                    }
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 2),
                        alignment: .leading, spacing: 12
                    ) {
                        ForEach(snapshot.cards) { card in
                            AgentFloorCardView(
                                view: AgentFloorCardPresentation(card: card, asOf: snapshot.asOf), roster: roster, needsYou: needsYou,
                                connect: connect, openTask: openTask, openItem: openItem)
                                .id(card.id)
                        }
                    }
                    if !snapshot.disabledSeats.isEmpty {
                        disabled(snapshot.disabledSeats)
                    }
                }
                .padding(.bottom, 8)
            }
            .onChange(of: disabledSelection, initial: true) { _, selected in
                if selected != nil { showsDisabled = true }
            }
            .task(id: scrollTarget) {
                if let scrollTarget {
                    reader.scrollTo(scrollTarget, anchor: .center)
                    didRevealAgent(scrollTarget)
                }
            }
        }
    }

    private func disabled(_ seats: [NamedSeat]) -> some View {
        DisclosureGroup(isExpanded: $showsDisabled) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(seats) { seat in
                    HStack {
                        Text(verbatim: seat.name)
                        Spacer()
                        AgentActionsMenu(agentID: seat.id, name: seat.name, roster: roster, items: [.change, .remove]) { item in
                            if item == .change {
                                Task { await roster.prepareChange(seat.id) }
                            } else {
                                roster.askToRemove(seat.id, name: seat.name)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    .id(seat.id)
                }
            }
        } label: {
            Text(AgentsCopy.disabledAgents.text)
                .font(.system(size: Tokens.FontSize.body, weight: .semibold))
        }
        .accessibilityLabel(AgentsCopy.disabledAgents.text)
    }
}

private struct AgentFloorCardView: View {
    let view: AgentFloorCardPresentation
    let roster: RosterModel
    let needsYou: NeedsYouModel
    let connect: () -> Void
    let openTask: (UUID) -> Void
    let openItem: (UUID) -> Void

    private var card: FloorCard { view.card }

    var body: some View {
        let row = view.rosterRow
        let state = AgentsCopy.state(card.state).text
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: row.name)
                    .font(.system(size: Tokens.FontSize.body, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                AgentActionsMenu(
                    agentID: row.id, name: row.name, roster: roster,
                    items: AgentActionsMenu.menuItems(for: row) + [.connect]
                ) { perform($0, row: row) }
            }
            secondary(AgentsCopy.role(card.seat.role).text)
            secondary(row.providerLine)
            Chip(text: state, tone: tone)
            if card.state != .notConnected && card.state != .notConnectedYet {
                secondary(row.connectionLine)
            }
            secondary(row.lastPolledLine)
            secondary(row.permissionsLine)
            if let line = row.addedByLine { secondary(line) }
            if let note = row.notTestedNote {
                Text(verbatim: note).foregroundStyle(Tokens.Tone.wait.foreground)
            }
            if let note = row.pausedNote { secondary(note) }
            work
            if let line = view.replyLine { secondary(line) }
            if let line = view.accountLine { secondary(line) }
            if card.state == .waitingOnYou { waiting }
        }
        .font(.system(size: Tokens.FontSize.small))
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(card.state == .idle ? Tokens.Palette.line.opacity(0.4) : Tokens.Palette.surface, in: shape)
        .overlay(shape.strokeBorder(card.state == .waitingOnYou ? Tokens.Tone.wait.foreground : Tokens.Palette.line))
        .accessibilityElement(children: .contain)
    }

    private var tone: Tokens.Tone {
        switch card.state {
        case .waitingOnYou, .waitingForAnAccount: .wait
        case .working, .startingATask, .reviewing, .doingAJob, .replyingInChat: .info
        case .stopped, .notConnected: .stop
        case .paused, .notConnectedYet, .idle: .plain
        }
    }

    @ViewBuilder
    private var work: some View {
        if let task = view.workTask {
            Text(verbatim: task.title)
                .font(.system(size: Tokens.FontSize.body, weight: .semibold))
        }
        if let project = view.projectLine { secondary(project) }
        if let line = view.workLine { secondary(line) }
        if let criterion = view.criterion { Text(verbatim: criterion) }
        if let line = view.progressLine {
            if let progress = view.progress {
                ProgressView(value: progress) { Text(verbatim: line) }
            } else {
                secondary(line)
            }
        }
        if let line = view.spendLine { secondary(line) }
        if view.showsNextTask {
            if let next = card.nextBuildTask {
                secondary(AgentsCopy.nextBuildTask.text)
                Text(verbatim: next.title)
                    .font(.system(size: Tokens.FontSize.body, weight: .semibold))
            } else {
                secondary(AgentsCopy.noNextBuildTask.text)
            }
        }
    }

    @ViewBuilder
    private var waiting: some View {
        if let line = view.waitLine { secondary(line) }
        if let item = card.oldestItem, let title = view.oldestItemHeading {
            Text(verbatim: title).fontWeight(.medium)
            if let options = view.inlineOptions(model: needsYou) {
                if let needed = NeedsYouCopy.needed(for: item.kind) { secondary(needed) }
                if let tried = item.tried { Text(verbatim: tried) }
                if let agent = item.agentName, agent != card.seat.name { secondary(agent) }
                if let task = options.row.taskID {
                    Button(AgentsCopy.openTask.text) { openTask(task) }
                        .accessibilityLabel(view.actionLabel(.openTask))
                }
                options
            } else if let detail = item.detail, !detail.isEmpty {
                Text(verbatim: detail)
            }
            Button(AgentsCopy.openItem.text) { openItem(item.id) }
                .accessibilityLabel(view.actionLabel(.openItem))
            if let more = view.moreItemsLine { secondary(more) }
        } else {
            secondary(view.waitReasonLine)
            if let task = view.workTask {
                Button(AgentsCopy.openTask.text) { openTask(task.id) }
                    .accessibilityLabel(view.actionLabel(.openTask))
            }
        }
    }

    private func secondary(_ line: String) -> some View {
        Text(verbatim: line).foregroundStyle(Tokens.Palette.text2)
    }

    private func perform(_ item: AgentsCopy, row: RosterRow) {
        switch item {
        case .start: Task { await roster.start(row.id, presented: row) }
        case .stop: Task { await roster.stop(row.id, presented: row) }
        case .pause: Task { await roster.pause(row.id, presented: row) }
        case .resume: Task { await roster.resume(row.id, presented: row) }
        case .change: Task { await roster.prepareChange(row.id) }
        case .remove: roster.askToRemove(row.id, name: row.name)
        case .connect: connect()
        default: break
        }
    }
}

extension AgentFloorCardPresentation {
    @MainActor
    func inlineOptions(model: NeedsYouModel) -> NeedsYouOptions? {
        guard card.state == .waitingOnYou, let item = card.oldestItem else { return nil }
        let row = model.row(for: item)
        return row.solutions.isEmpty ? nil : NeedsYouOptions(row: row, model: model, sourceID: card.id)
    }
}

struct AgentActionsMenu: View {
    let agentID: UUID
    let name: String
    let roster: RosterModel
    let items: [AgentsCopy]
    let perform: (AgentsCopy) -> Void

    var body: some View {
        HStack(spacing: 6) {
            if roster.isBusy(agentID) {
                ProgressView().controlSize(.small)
                if let working = roster.working[agentID] { Text(working.text) }
            }
            Menu {
                ForEach(items, id: \.self) { item in
                    Button(item.text, role: item == .remove ? .destructive : nil) { perform(item) }
                        .accessibilityLabel(AgentsCopy.agentAction.filled(["action": item.text, "agent": name]))
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(roster.isBusy(agentID))
            .accessibilityLabel(AgentsCopy.agentActions.filled(["agent": name]))
            if let failure = roster.failure(for: agentID) {
                Text(verbatim: failure)
                    .font(.system(size: Tokens.FontSize.small, weight: .medium))
                    .foregroundStyle(Tokens.Tone.stop.foreground)
            }
        }
    }

    static func menuItems(for row: RosterRow) -> [AgentsCopy] {
        var items: [AgentsCopy] = []
        if row.canStart { items.append(.start) }
        if row.canStop { items.append(.stop) }
        if row.canPause { items.append(.pause) }
        if row.canResume { items.append(.resume) }
        if row.canChange { items.append(.change) }
        items.append(.remove)
        return items
    }
}
