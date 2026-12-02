import Foundation
import LeverageKit

/// Selected mentions and the attachment keep their ids. Unselected text the
/// owner types stays plain text, even when it happens to spell an agent name.
struct MentionDraft: Equatable {
    enum Query: Equatable {
        case agent(String)
        case task(String)
    }

    enum ProjectChoice: Hashable {
        case unselected
        case noProject
        case project(UUID)
    }

    struct Selection: Identifiable, Equatable {
        let id: UUID
        let name: String
    }

    var text = ""
    private(set) var agents: [Selection] = []
    private(set) var task: Selection?
    var delegate = false
    var requestsTask = false
    var project = ProjectChoice.unselected

    var seatIDs: [UUID] { agents.map(\.id) }
    var isTooLong: Bool { trimmed.unicodeScalars.count > AddCommentRequest.textLimit }
    var sendableText: String? { trimmed.isEmpty || isTooLong ? nil : trimmed }
    var canDelegate: Bool { agents.count == 1 && task != nil }
    var canRequestTask: Bool { agents.count == 1 }
    var chatCanSend: Bool {
        sendableText != nil && (!requestsTask || (canRequestTask && project != .unselected))
    }

    var query: Query? { queryToken?.query }

    mutating func pickAgent(id: UUID, name: String) {
        guard agents.count < 5, !seatIDs.contains(id) else { return }
        if case .agent = query { removeQuery() }
        agents.append(Selection(id: id, name: name))
        if !canRequestTask {
            delegate = false
            requestsTask = false
        }
    }

    mutating func pickTask(id: UUID, title: String) {
        if case .task = query { removeQuery() }
        task = Selection(id: id, name: title)
    }

    mutating func removeAgent(_ id: UUID) {
        agents.removeAll { $0.id == id }
        if !canRequestTask {
            delegate = false
            requestsTask = false
        }
    }

    mutating func removeTask() {
        task = nil
        delegate = false
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var queryToken: (index: String.Index, query: Query)? {
        guard let index = text.lastIndex(where: { $0 == "@" || $0 == "#" }),
              index == text.startIndex || text[text.index(before: index)].isWhitespace
        else { return nil }
        let suffix = text[text.index(after: index)...]
        guard !suffix.contains(where: \.isNewline) else { return nil }
        let term = suffix.trimmingCharacters(in: .whitespaces)
        return (index, text[index] == "@" ? .agent(term) : .task(term))
    }

    private mutating func removeQuery() {
        guard let token = queryToken else { return }
        text.removeSubrange(token.index...)
    }
}
