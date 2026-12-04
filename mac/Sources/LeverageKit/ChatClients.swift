import Foundation

extension AgentClient {
    public func chat(before: UUID?) async throws -> ChatPage {
        try await transport.read(.getChat, query: chatCursor(before))
    }

    public func startMention(mentionID: UUID, key: IdempotencyKey) async throws -> CommandOutcome<MentionStartResult> {
        try await transport.command(.startMention, path: ["id": mentionID.contractString], key: key)
    }

    public func mention(mentionID: UUID, attemptID: UUID) async throws -> MentionMaterial {
        try await transport.read(.getMention, path: ["id": mentionID.contractString],
                                 query: [URLQueryItem(name: "attempt", value: attemptID.contractString)])
    }

    public func replyToMention(mentionID: UUID, _ request: MentionReplyRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<MentionReplyResult> {
        try await transport.command(.replyToMention, path: ["id": mentionID.contractString], body: request, key: key)
    }

    public func reportMentionCost(mentionID: UUID, _ request: MentionCostRequest, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await transport.command(.reportMentionCost, path: ["id": mentionID.contractString], body: request, key: key)
    }

    public func failMention(mentionID: UUID, _ request: MentionFailRequest, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await transport.command(.failMention, path: ["id": mentionID.contractString], body: request, key: key)
    }
}

extension OwnerClient {
    public func ownerChat(before: UUID?) async throws -> OwnerChatPage {
        try await transport.read(.getOwnerChat, query: chatCursor(before))
    }

    public func postChatMessage(_ request: PostChatMessageRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<ChatPosted> {
        try await transport.command(.postChatMessage, body: request, key: key)
    }

    public func deleteChatMessage(messageID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await transport.command(.deleteChatMessage, path: ["id": messageID.contractString], key: key)
    }

    public func withdrawMention(mentionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await transport.command(.withdrawMention, path: ["id": mentionID.contractString], key: key)
    }

    public func askMentionAgain(mentionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await transport.command(.askMentionAgain, path: ["id": mentionID.contractString], key: key)
    }

    public func replyToAgentMention(mentionID: UUID, text: String, binding: SolutionBinding?, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await transport.command(.replyToAgentMention, path: ["id": mentionID.contractString],
                                    body: ReplyToAgentMentionRequest(text: text, binding: binding), key: key)
    }

    public func dismissAgentMention(mentionID: UUID, binding: SolutionBinding?, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await transport.command(.dismissAgentMention, path: ["id": mentionID.contractString],
                                    body: DismissAgentMentionRequest(binding: binding), key: key)
    }

    public func setDelegate(taskID: UUID, seatID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await transport.command(.setDelegate, path: ["id": taskID.contractString],
                                    body: SetDelegateRequest(seatID: seatID), key: key)
    }

    public func clearDelegate(taskID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await transport.command(.clearDelegate, path: ["id": taskID.contractString], key: key)
    }
}

private func chatCursor(_ before: UUID?) -> [URLQueryItem] {
    guard let before else { return [] }
    return [URLQueryItem(name: "before", value: before.contractString)]
}
