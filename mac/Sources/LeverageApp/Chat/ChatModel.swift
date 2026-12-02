import Foundation
import LeverageKit
import Observation

@MainActor
@Observable
final class ChatModel {
    enum Command: Hashable { case post, delete(UUID), withdraw(UUID), askAgain(UUID) }

    var draft = MentionDraft()
    var pendingDeletion: UUID?
    private(set) var messages: [OwnerChatMessage] = []
    private(set) var before: UUID?
    private(set) var names: [UUID: String] = [:]
    private(set) var hasLoaded = false
    private(set) var isReading = false
    private(set) var readFailure: ShellCopy?
    private(set) var commandFailure: ShellCopy?
    private(set) var sending: Command?
    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private var keys: [Command: IdempotencyKey] = [:]
    @ObservationIgnored private var postRequest: PostChatMessageRequest?

    init(api: any OwnerAPI) { self.api = api }

    func loadedSource(_ id: UUID?) -> UUID? {
        guard let id, messages.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    func follow(revealing messageID: UUID? = nil, every interval: Duration = .seconds(4)) async {
        var reveal = messageID
        while !Task.isCancelled {
            await load(revealing: reveal)
            if hasLoaded && !isReading && readFailure == nil { reveal = nil }
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }

    func load(revealing messageID: UUID? = nil) async {
        guard !isReading else { return }
        isReading = true
        defer { isReading = false }
        do {
            var cursor: UUID?
            var collected: [OwnerChatMessage] = []
            var remaining = Set([messages.first?.id, messageID].compactMap { $0 })
            repeat {
                let page = try await api.ownerChat(before: cursor)
                // The server orders each page oldest first, including timestamp ties.
                collected.insert(contentsOf: page.messages, at: 0)
                let previousCursor = cursor
                cursor = page.before
                if previousCursor == cursor { cursor = nil }
                remaining.subtract(page.messages.map(\.id))
            } while cursor != nil && !remaining.isEmpty
            try Task.checkCancellation()
            messages = collected
            before = cursor
            hasLoaded = true
            readFailure = nil
            await readNames()
        } catch {
            if !Task.isCancelled { readFailure = ShellCopy.sentence(for: error) }
        }
    }

    func loadEarlier() async {
        guard !isReading, let before else { return }
        isReading = true
        defer { isReading = false }
        do {
            let page = try await api.ownerChat(before: before)
            try Task.checkCancellation()
            messages.insert(contentsOf: page.messages, at: 0)
            self.before = page.before == before ? nil : page.before
            readFailure = nil
            await readNames()
        } catch {
            if !Task.isCancelled { readFailure = ShellCopy.sentence(for: error) }
        }
    }

    private func readNames() async {
        guard messages.contains(where: { $0.mentions.contains { $0.seatID != nil && $0.seatName == nil } }),
              let seats = try? await api.seats(), !Task.isCancelled else { return }
        for seat in seats.seats { names[seat.id] = seat.name }
    }

    func send() async {
        guard sending == nil, draft.chatCanSend, let text = draft.sendableText else { return }
        let snapshot = draft
        let taskRequest: NewTaskRequest? = if snapshot.requestsTask {
            switch snapshot.project {
            case .project(let id): NewTaskRequest(projectID: id)
            case .noProject, .unselected: NewTaskRequest(projectID: nil)
            }
        } else { nil }
        let request = PostChatMessageRequest(text: text, taskID: snapshot.task?.id,
                                             mentionedSeatIDs: snapshot.seatIDs,
                                             delegate: snapshot.canDelegate && snapshot.delegate,
                                             newTaskRequest: taskRequest)
        if postRequest != request { keys[.post] = nil }
        postRequest = request
        let sent = await run(.post) { key in
            _ = try await self.api.postChatMessage(request, key: key).completedResult()
        }
        if sent && draft == snapshot { draft = MentionDraft() }
    }

    func delete(_ id: UUID) async {
        await run(.delete(id)) {
            _ = try await self.api.deleteChatMessage(messageID: id, key: $0).completedResult()
        }
    }

    func withdraw(_ id: UUID) async {
        await run(.withdraw(id)) {
            _ = try await self.api.withdrawMention(mentionID: id, key: $0).completedResult()
        }
    }

    func askAgain(_ status: OwnerMentionStatus) async {
        guard status.canAskAgain else { return }
        await run(.askAgain(status.id), fixedKey: status.askAgainKey) {
            _ = try await self.api.askMentionAgain(mentionID: status.id, key: $0).completedResult()
        }
    }

    @discardableResult
    private func run(
        _ command: Command, fixedKey: IdempotencyKey? = nil, operation: (IdempotencyKey) async throws -> Void
    ) async -> Bool {
        guard sending == nil else { return false }
        sending = command
        defer { sending = nil }
        commandFailure = nil
        let key = fixedKey ?? keys[command] ?? IdempotencyKey()
        if fixedKey == nil { keys[command] = key }
        do {
            try await operation(key)
            keys[command] = nil
            await load()
            return true
        } catch {
            commandFailure = ShellCopy.sentence(for: error)
            if !IdempotencyKey.isKept(after: error) { keys[command] = nil }
            return false
        }
    }
}
