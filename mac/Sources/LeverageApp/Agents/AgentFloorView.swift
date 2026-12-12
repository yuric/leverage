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

    @Environment(\.themeLayout) private var layout
    @State private var globeSelection: UUID?
    @State private var showsDisabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                notice
                if let overPlanCount {
                    OverPlanCountNote(feature: .agents, over: overPlanCount)
                }
                Spacer(minLength: 0)
                Button(action: connect) {
                    Label(AgentsCopy.addAgent.text, systemImage: "plus")
                }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityLabel(AgentsCopy.addAgent.text)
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
                .font(.system(size: Tokens.FontSize.small, weight: .medium))
                .foregroundStyle(Tokens.Palette.text2)
        case .signedOut:
            Text(ShellCopy.transportUnauthenticated.text)
                .font(.system(size: Tokens.FontSize.small, weight: .medium))
                .foregroundStyle(Tokens.Tone.stop.foreground)
        case .failed(let copy):
            Text(copy.text)
                .font(.system(size: Tokens.FontSize.small, weight: .medium))
                .foregroundStyle(Tokens.Tone.stop.foreground)
        case .loaded:
            if let summary = layout.agentGlobe ? floor.summary : floor.teamSummary {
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
            GeometryReader { proxy in
                let globe = layout.agentGlobe ? AgentGlobeLayout(floor: snapshot, available: proxy.size) : nil
                HStack(spacing: 12) {
                    rosterCards(snapshot, showsGlobe: globe != nil)
                    if let globe {
                        AgentGlobe(layout: globe, selected: globeSelection) { id in
                            globeSelection = id
                            reader.scrollTo(id, anchor: .center)
                        }
                    }
                }
            }
            .onChange(of: snapshot.cards.map(\.id)) { _, ids in
                if let globeSelection, !ids.contains(globeSelection) { self.globeSelection = nil }
            }
            .onChange(of: disabledSelection, initial: true) { _, selected in
                if selected != nil { showsDisabled = true }
            }
            .task(id: scrollTarget) {
                if let scrollTarget {
                    globeSelection = enabledSelection
                    reader.scrollTo(scrollTarget, anchor: .center)
                    didRevealAgent(scrollTarget)
                }
            }
        }
    }

    private func rosterCards(_ snapshot: AgentFloor, showsGlobe: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if snapshot.cards.isEmpty {
                    if snapshot.disabledSeats.isEmpty {
                        emptyState
                    } else {
                        Text(AgentsCopy.noEnabledAgents.text)
                            .font(.system(size: Tokens.FontSize.small))
                            .foregroundStyle(Tokens.Palette.text2)
                    }
                }
                if !snapshot.cards.isEmpty {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 290), spacing: 12, alignment: .top)],
                        alignment: .leading, spacing: 12
                    ) {
                        ForEach(snapshot.cards) { card in
                            AgentFloorCardView(
                                view: AgentFloorCardPresentation(card: card, asOf: snapshot.asOf),
                                roster: roster, needsYou: needsYou,
                                connect: connect, openTask: openTask, openItem: openItem,
                                isSelected: showsGlobe && globeSelection == card.id,
                                select: showsGlobe ? { globeSelection = card.id } : nil)
                                .id(card.id)
                        }
                    }
                }
                if !snapshot.disabledSeats.isEmpty {
                    disabled(snapshot.disabledSeats)
                }
            }
            .padding(.bottom, 8)
        }
    }

    private var emptyState: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
        return VStack(alignment: .leading, spacing: 10) {
            Text(AgentsCopy.empty.text)
                .font(.system(size: Tokens.FontSize.body))
                .foregroundStyle(Tokens.Palette.text2)
            HStack(spacing: 10) {
                Button(action: connect) {
                    Label(AgentsCopy.addAgent.text, systemImage: "plus")
                }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityLabel(AgentsCopy.addAgent.text)

                Button(AgentsCopy.addLogin.text, action: openCredentials)
                    .buttonStyle(CompactCardButtonStyle())
                    .accessibilityLabel(AgentsCopy.addLogin.text)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Palette.surface, in: shape)
        .overlay(shape.strokeBorder(Tokens.Palette.line, lineWidth: 1))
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
    }
}

private struct AgentFloorCardView: View {
    let view: AgentFloorCardPresentation
    let roster: RosterModel
    let needsYou: NeedsYouModel
    let connect: () -> Void
    let openTask: (UUID) -> Void
    let openItem: (UUID) -> Void

    let isSelected: Bool
    let select: (() -> Void)?

    @State private var showsDetails = false

    private var card: FloorCard { view.card }

    var body: some View {
        let row = view.rosterRow
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
        let borderColor = card.state == .waitingOnYou ? Tokens.Tone.wait.foreground : Tokens.Palette.line
        let borderWidth: CGFloat = card.state == .waitingOnYou ? 1.5 : 1

        VStack(alignment: .leading, spacing: 8) {
            header(row: row)
            middleBody(row: row)
            if let failure = roster.failure(for: row.id) {
                Text(verbatim: failure)
                    .font(.system(size: Tokens.FontSize.small, weight: .medium))
                    .foregroundStyle(Tokens.Tone.stop.foreground)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if view.hasDetails {
                detailsToggle
                if showsDetails {
                    detailsBox(row: row)
                }
            }
        }
        .font(.system(size: Tokens.FontSize.small))
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            view.isCalmIdle ? Tokens.Palette.surface.opacity(0.75) : Tokens.Palette.surface,
            in: shape
        )
        .overlay(shape.strokeBorder(borderColor, lineWidth: borderWidth))
        .overlay {
            if isSelected {
                shape.inset(by: 3).strokeBorder(Tokens.Palette.primary, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .opacity(view.isCalmIdle && !showsDetails && !isSelected ? 0.88 : 1)
        .accessibilityElement(children: .contain)
    }

    private func header(row: RosterRow) -> some View {
        let urgentTone: Tokens.Tone? = (view.statusTone == .wait || view.statusTone == .stop) ? view.statusTone : nil
        return HStack(alignment: .center, spacing: 8) {
            if let select {
                Button(action: select) {
                    identity(row: row, urgentTone: urgentTone)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(AgentsCopy.showOnGlobe.filled(["agent": row.name]))
                .accessibilityHint(AgentsCopy.showOnGlobe.filled(["agent": row.name]))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            } else {
                identity(row: row, urgentTone: urgentTone)
            }
            if view.isExternalPrompt {
                Text(AgentsCopy.externalPromptTag.text)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Tokens.Palette.muted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Tokens.Palette.inset, in: Capsule())
                    .overlay(Capsule().strokeBorder(Tokens.Palette.lineSoft, lineWidth: 1))
                    .layoutPriority(1)
            }
            AgentActionsMenu(
                agentID: row.id, name: row.name, roster: roster,
                items: AgentActionsMenu.menuItems(for: row) + [.connect],
                showsFailureInline: false
            ) { perform($0, row: row) }
        }
    }

    private func identity(row: RosterRow, urgentTone: Tokens.Tone?) -> some View {
        HStack(spacing: 8) {
            ProviderMarkView(group: view.providerGroup, size: .compact)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: row.name)
                    .font(.system(size: Tokens.FontSize.body, weight: .semibold))
                    .foregroundStyle(Tokens.Palette.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityAddTraits(.isHeader)
                roleStatusLine(urgentTone: urgentTone)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Tokens.Palette.primary)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private func middleBody(row: RosterRow) -> some View {
        if card.state == .waitingOnYou {
            waitingBody
        } else {
            if card.work != nil {
                activeWorkBody
            } else {
                calmOrNonWorkBody(row: row)
            }
            if card.state == .waitingForAnAccount, let account = view.accountLine {
                Text(verbatim: account)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Tone.wait.foreground)
                    .fixedSize(horizontal: false, vertical: true)
            } else if card.state == .stopped || card.state == .notConnected {
                Text(verbatim: row.connectionLine)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Tone.stop.foreground)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if card.work != nil, let reply = view.replyLine {
                secondary(reply)
            }
        }
    }

    @ViewBuilder
    private var activeWorkBody: some View {
        if let task = view.workTask {
            Text(verbatim: task.title)
                .font(.system(size: Tokens.FontSize.small, weight: .medium))
                .foregroundStyle(Tokens.Palette.text2)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        } else if let workLine = view.workLine {
            Text(verbatim: workLine)
                .font(.system(size: Tokens.FontSize.small, weight: .medium))
                .foregroundStyle(Tokens.Palette.text2)
        }
        if let progress = view.progress {
            let clamped = min(1, max(0, progress))
            let bar = GeometryReader { proxy in
                Capsule()
                    .fill(Tokens.Palette.track)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(Tokens.Palette.primary)
                            .frame(width: proxy.size.width * clamped)
                    }
            }
            .frame(height: 3)
            if let line = view.progressLine {
                bar
                    .help(line)
                    .accessibilityLabel(line)
            } else {
                bar
            }
        }
        if case .provisional = card.work {
            Text(AgentsCopy.checksRunning.text)
                .font(.system(size: Tokens.FontSize.badge))
                .foregroundStyle(Tokens.Palette.muted)
        }
        if card.state == .paused {
            mutedLine(AgentsCopy.pausedShort.text)
        }
    }

    @ViewBuilder
    private func calmOrNonWorkBody(row: RosterRow) -> some View {
        switch card.state {
        case .notConnectedYet:
            mutedLine(AgentsCopy.waitingToJoin.text)
        case .paused:
            mutedLine(AgentsCopy.pausedShort.text)
        case .replyingInChat:
            if let reply = view.replyLine { secondary(reply) }
        case .idle:
            if view.showsNextTask, let next = card.nextBuildTask {
                mutedLine(AgentsCopy.upNext(next.title))
            } else {
                mutedLine(AgentsCopy.readyForNextTask.text)
            }
        case .waitingForAnAccount, .stopped, .notConnected, .waitingOnYou:
            EmptyView()
        case .working, .startingATask, .reviewing, .doingAJob:
            if let line = view.replyLine { secondary(line) }
        }
    }

    @ViewBuilder
    private var waitingBody: some View {
        if let item = card.oldestItem, let title = view.oldestItemHeading {
            Text(verbatim: title)
                .font(.system(size: Tokens.FontSize.small, weight: .medium))
                .foregroundStyle(Tokens.Palette.text2)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            let options = view.inlineOptions(model: needsYou)
            if let options {
                options
            } else if let detail = item.detail, !detail.isEmpty {
                Text(verbatim: detail)
                    .font(.system(size: Tokens.FontSize.badge))
                    .foregroundStyle(Tokens.Palette.text2)
                    .lineLimit(2)
            }
            HStack(spacing: 8) {
                Button {
                    openItem(item.id)
                } label: {
                    HStack(spacing: 4) {
                        Text(AgentsCopy.openItemShort.text)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                }
                .buttonStyle(CompactCardButtonStyle())
                .accessibilityLabel(view.actionLabel(.openItem))

                if let taskID = options?.row.taskID ?? view.workTask?.id {
                    Button(AgentsCopy.openTask.text) { openTask(taskID) }
                        .buttonStyle(CompactCardButtonStyle())
                        .accessibilityLabel(view.actionLabel(.openTask))
                }
            }
            if let more = view.moreItemsLine {
                mutedLine(more)
            }
        } else {
            Text(verbatim: view.waitReasonLine)
                .font(.system(size: Tokens.FontSize.small, weight: .medium))
                .foregroundStyle(Tokens.Palette.text2)
                .fixedSize(horizontal: false, vertical: true)
            if let task = view.workTask {
                Button(AgentsCopy.openTask.text) { openTask(task.id) }
                    .buttonStyle(CompactCardButtonStyle())
                    .accessibilityLabel(view.actionLabel(.openTask))
            }
        }
    }

    private var detailsToggle: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { showsDetails.toggle() }
        } label: {
            HStack(spacing: 4) {
                Text(AgentsCopy.detailsToggle.text)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(showsDetails ? 90 : 0))
            }
            .font(.system(size: Tokens.FontSize.badge, weight: .medium))
            .foregroundStyle(Tokens.Palette.muted)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AgentsCopy.detailsToggle.text)
    }

    private func roleStatusLine(urgentTone: Tokens.Tone?) -> some View {
        var rolePart = AttributedString(AgentsCopy.role(card.seat.role).text + " · ")
        rolePart.foregroundColor = Tokens.Palette.muted
        var statusPart = AttributedString(view.statusLabel)
        statusPart.foregroundColor = urgentTone?.foreground ?? Tokens.Palette.muted
        rolePart.append(statusPart)
        return Text(rolePart)
            .font(.system(size: Tokens.FontSize.badge))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var showsReplyInBody: Bool {
        guard view.replyLine != nil, card.state != .waitingOnYou else { return false }
        if card.work != nil { return true }
        switch card.state {
        case .replyingInChat, .working, .startingATask, .reviewing, .doingAJob: return true
        case .notConnectedYet, .paused, .idle, .waitingForAnAccount, .stopped, .notConnected, .waitingOnYou: return false
        }
    }

    private func detailsBox(row: RosterRow) -> some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous)
        let connectionDetail: String? = switch card.state {
        case .stopped, .notConnected, .notConnectedYet: nil
        default: row.connectionLine
        }
        let lines: [String] = [
            row.providerLine,
            row.loginLine ?? (view.isExternalPrompt ? AgentsCopy.stateConnectsOnItsOwn.text : nil),
            connectionDetail,
            row.lastPolledLine,
            row.permissionsLine,
            row.addedByLine,
            view.projectLine,
            view.workLine,
            view.criterion,
            view.progressLine,
            view.spendLine,
            view.waitLine,
            showsReplyInBody ? nil : view.replyLine,
            row.pausedNote,
        ].compactMap { $0 }

        return VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(verbatim: line)
                    .font(.system(size: Tokens.FontSize.badge))
                    .foregroundStyle(Tokens.Palette.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = row.notTestedNote {
                Text(verbatim: note)
                    .font(.system(size: Tokens.FontSize.badge, weight: .medium))
                    .foregroundStyle(Tokens.Tone.wait.foreground)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Palette.inset, in: shape)
        .overlay(shape.strokeBorder(Tokens.Palette.lineSoft, lineWidth: 1))
    }

    private func secondary(_ line: String) -> some View {
        Text(verbatim: line).foregroundStyle(Tokens.Palette.text2)
    }

    private func mutedLine(_ line: String) -> some View {
        Text(verbatim: line)
            .font(.system(size: Tokens.FontSize.badge))
            .foregroundStyle(Tokens.Palette.muted)
            .lineLimit(1)
            .truncationMode(.tail)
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

private struct CompactCardButtonStyle: ButtonStyle {
    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        configuration.label
            .font(.system(size: Tokens.FontSize.badge, weight: .medium))
            .foregroundStyle(Tokens.Palette.text2)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Tokens.Palette.inset.opacity(configuration.isPressed ? 0.7 : 1),
                in: RoundedRectangle(cornerRadius: Tokens.Radius.chip + 1, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Tokens.Radius.chip + 1, style: .continuous)
                    .strokeBorder(Tokens.Palette.line, lineWidth: 1)
            )
            .contentShape(Rectangle())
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
    var showsFailureInline = true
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
                Image(systemName: "ellipsis")
                    .foregroundStyle(Tokens.Palette.muted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(roster.isBusy(agentID))
            .accessibilityLabel(AgentsCopy.agentActions.filled(["agent": name]))
            if showsFailureInline, let failure = roster.failure(for: agentID) {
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
