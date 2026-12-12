import LeverageKit
import SwiftUI

struct MentionComposer: View {
    @Binding var draft: MentionDraft
    let api: any OwnerAPI
    let placeholder: String
    var allowsAttachments = false
    var allowsMentions = true
    var searchesEnabled = true
    @Binding var askingAnotherThan: UUID?
    @State private var floor: AgentFloor?
    @State private var tasks: [MentionDraft.Selection] = []
    @State private var answeredTaskTitle: String?
    @State private var failure: ShellCopy?
    @FocusState private var focused: Bool

    private var query: MentionDraft.Query? {
        guard searchesEnabled else { return nil }
        if allowsMentions && askingAnotherThan != nil && draft.agents.count < 5 { return .agent("") }
        switch draft.query {
        case .agent where allowsMentions && draft.agents.count < 5: return draft.query
        case .task where allowsAttachments: return draft.query
        default: return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let task = draft.task { token(task.name) { draft.removeTask() } }
            if !draft.agents.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack { agentTokens }
                    VStack(alignment: .leading) { agentTokens }
                }
            }
            if Self.showsBestEffortNote(for: draft) {
                // The notice can wrap. A fit check should not reserve a
                // full line of unwrapped text ahead of the draft actions.
                Text(ChatCopy.bestEffortReplies.text)
                    .font(.callout).foregroundStyle(Tokens.Palette.text2)
                    .frame(idealWidth: 340, alignment: .leading)
            }
            TextField(placeholder, text: $draft.text, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...8)
                .focused($focused)
                .accessibilityLabel(placeholder)
            if let query {
                picker(query)
                    .padding(8)
                    .background(Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.control))
            }
        }
        .onChange(of: askingAnotherThan) { _, excluded in
            if excluded != nil { focused = true }
        }
        .task(id: query) { await load(query) }
    }

    /// FR-131: while a message or comment mentions an agent, the composer
    /// says that an app-run reply is best-effort and that one on a tool with
    /// no read-only mode runs with its tools on (ADR 0033).
    static func showsBestEffortNote(for draft: MentionDraft) -> Bool { !draft.agents.isEmpty }

    private var agentTokens: some View {
        ForEach(draft.agents) { agent in
            token(ChatCopy.mentioning.filled(["agent": agent.name])) { draft.removeAgent(agent.id) }
        }
    }

    private func token(_ name: String, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: name)
            Button(action: remove) { Image(systemName: "xmark.circle") }
                .buttonStyle(.borderless)
                .accessibilityLabel(ChatCopy.remove.filled(["name": name]))
        }.font(.callout)
    }

    @ViewBuilder
    private func picker(_ query: MentionDraft.Query) -> some View {
        if let failure {
            Text(failure.text).foregroundStyle(Tokens.Tone.stop.foreground)
        } else {
            switch query {
            case .agent(let term): agentPicker(term)
            case .task(let term): taskPicker(term)
            }
        }
        if askingAnotherThan != nil {
            Button(NeedsYouCopy.goBack.text) { askingAnotherThan = nil }
        }
    }

    @ViewBuilder
    private func agentPicker(_ term: String) -> some View {
        if let floor {
            let matches = floor.cards.filter {
                $0.id != askingAnotherThan && !draft.seatIDs.contains($0.id) &&
                    (term.isEmpty || $0.seat.name.localizedStandardContains(term))
            }.sorted { $0.seat.name.localizedStandardCompare($1.seat.name) == .orderedAscending }
            if matches.isEmpty { Text(ChatCopy.noAgents.text) }
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(matches) { card in
                        let label = [card.seat.name, AgentsCopy.role(card.seat.role).text,
                                     AgentsCopy.state(card.state).text].joined(separator: " · ")
                        Button {
                            draft.pickAgent(id: card.id, name: card.seat.name)
                            askingAnotherThan = nil
                            focused = true
                        } label: {
                            Text(verbatim: label)
                        }.buttonStyle(.link)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 150)
        } else {
            ProgressView().controlSize(.small).accessibilityLabel(AgentsCopy.loading.text)
        }
    }

    @ViewBuilder
    private func taskPicker(_ term: String) -> some View {
        if term.isEmpty {
            Text(ChatCopy.searchTasks.text)
        } else if answeredTaskTitle != term {
            ProgressView().controlSize(.small).accessibilityLabel(ChatCopy.searchTasks.text)
        } else if tasks.isEmpty {
            Text(ChatCopy.noTasks.text)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(tasks) { task in
                        Button {
                            draft.pickTask(id: task.id, title: task.name)
                            focused = true
                        } label: {
                            Text(verbatim: task.name)
                        }.buttonStyle(.link)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 150)
        }
    }

    private func load(_ query: MentionDraft.Query?) async {
        tasks = []
        answeredTaskTitle = nil
        failure = nil
        guard let query else {
            floor = nil
            return
        }
        do {
            switch query {
            case .agent:
                guard floor == nil else { return }
                let now = Calendar.autoupdatingCurrent.startOfDay(for: .now)
                let result = try await api.agentFloor(since: now)
                try Task.checkCancellation()
                floor = result
            case .task(let term):
                guard !term.isEmpty else { return }
                try await Task.sleep(for: .milliseconds(120))
                let result = try await api.searchWorkspace(query: term)
                try Task.checkCancellation()
                tasks = result.results.compactMap {
                    guard $0.kind == .task, let id = UUID(uuidString: $0.id) else { return nil }
                    return MentionDraft.Selection(id: id, name: $0.name)
                }
                answeredTaskTitle = term
            }
        } catch {
            if !Task.isCancelled { failure = ShellCopy.sentence(for: error) }
        }
    }
}

struct MentionStatusRow: View {
    let display: MentionDisplay
    let disabled: Bool
    let askAnother: () -> Void
    let askAgain: () -> Void
    let withdraw: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: display.line)
                .foregroundStyle(Tokens.Palette.text2)
            if display.needsCapability {
                Text(ChatCopy.cannotReply.text).foregroundStyle(Tokens.Palette.text2)
            }
            if display.canWithdraw && display.status.seatID != nil {
                HStack {
                    switch display.action {
                    case .askAgain: Button(ChatCopy.askAgain.text, action: askAgain)
                    case .askAnother: Button(ChatCopy.askAnother.text, action: askAnother)
                    case nil: EmptyView()
                    }
                    Button(ChatCopy.withdraw.text, action: withdraw)
                }.disabled(disabled)
            }
        }
        .font(.callout)
        .accessibilityElement(children: .contain)
    }
}
