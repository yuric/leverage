enum ChatCopy: OwnerFacingCopy {
    case workspaceChat, openChat
    case notice, loading, empty, writeMessage, send, earlier, searchTasks, noTasks, noAgents
    case remove, deleteMessage, confirmDelete, deleted, newTask, project
    case chooseProject, delegate, delegateTo, delegateName, owner, anyAgent, waitingFor, clearDelegate
    case mentioning, replying, rearm, waiting, cannotReply, askAgain, askAnother, withdraw
    case withdrawn, noOrchestrator, tooManyMentions, mentionUnavailable, chatSource, taskSource, writeReply
    case textTooLong, taskAdded, replyInProgress, bestEffortReplies

    var text: String {
        switch self {
        case .workspaceChat: "Workspace chat"
        case .openChat: "Open Chat"
        case .notice: "Every connected agent can read this chat."
        case .loading: "Loading chat…"
        case .empty: "No messages yet."
        case .writeMessage: "Write a message"
        case .send: "Send"
        case .earlier: "Load earlier messages"
        case .searchTasks: "Type a task title to search."
        case .noTasks: "No tasks match."
        case .noAgents: "No agents match."
        case .remove: "Remove {name}"
        case .deleteMessage: "Delete message"
        case .confirmDelete: "Delete this message’s content?"
        case .deleted: "Deleted"
        case .newTask: "New task"
        case .project: "Project for the new task"
        case .chooseProject: "Choose a project"
        case .delegate: "Delegate"
        case .delegateTo: "Delegate to"
        case .delegateName: "Delegate to {agent}"
        case .owner: "Owner: You"
        case .anyAgent: "Any agent"
        case .waitingFor: "Waiting for {agent}"
        case .clearDelegate: "Let any agent take it"
        case .mentioning: "@{agent}"
        case .replying: "{agent} is replying…"
        case .rearm: "{agent}’s reply ended."
        case .waiting: "{agent} hasn’t replied yet."
        case .cannotReply: "This agent can’t reply in chat until it’s updated"
        case .askAgain: "Ask again"
        case .askAnother: "Ask another agent"
        case .withdraw: "Withdraw mention"
        case .withdrawn: "{agent}’s mention was withdrawn."
        case .noOrchestrator: "No orchestrator could take this mention."
        case .tooManyMentions: "The mention limit was reached."
        case .mentionUnavailable: "A mentioned agent couldn’t receive this mention."
        case .chatSource: "Open chat message"
        case .taskSource: "Open task comment"
        case .writeReply: "Write a reply"
        case .textTooLong: "Use 4,000 characters or fewer."
        case .taskAdded: "Task added"
        case .replyInProgress: "Replying in chat for {time}"
        case .bestEffortReplies:
            "An agent the app runs replies with best-effort isolation. "
                + "One whose tool has no read-only mode, such as Antigravity, replies with its tools on."
        }
    }
}
