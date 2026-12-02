import Foundation
import LeverageKit

struct MentionDisplay {
    enum Action { case askAgain, askAnother }

    let status: OwnerMentionStatus
    let now: Date
    let name: String

    var action: Action? {
        guard status.state == .waiting else { return nil }
        if status.canAskAgain { return .askAgain }
        return now.timeIntervalSince(status.openedAt) >= 600 ? .askAnother : nil
    }

    var canWithdraw: Bool { status.state == .waiting || status.state == .started }
    var needsCapability: Bool { status.seatID != nil && status.state == .waiting && !status.canReply }

    var line: String {
        guard status.seatID != nil else { return ChatCopy.mentioning.filled(["agent": TaskPageCopy.you.text]) }
        let copy: ChatCopy = switch (status.state, action) {
        case (.started, _): .replying
        case (.waiting, .askAgain): .rearm
        case (.waiting, .askAnother): .waiting
        case (.withdrawn, _): .withdrawn
        default: .mentioning
        }
        let text = copy.filled(["agent": status.seatName ?? name])
        guard action == .askAnother, let state = status.agentState else { return text }
        return text + " " + AgentsCopy.state(state).text
    }
}

extension OwnerMentionStatus {
    /// A repeated click on the same displayed end replays its receipt even
    /// if the seat has started and ended another attempt between reads.
    var askAgainKey: IdempotencyKey? {
        latestAttemptID.flatMap { IdempotencyKey("mention-rearm-\($0.contractString)") }
    }
}
