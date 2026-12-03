import Foundation
import LeverageKit
import Testing

@testable import LeverageApp

@Suite("Chat and task mentions")
struct ChatPresentationTests {
    @Test("FR-125 attaches a task by title and validates trimmed text")
    func taskSearchAndText() {
        var draft = MentionDraft()
        draft.text = "Check this #Invite email"
        #expect(draft.query == .task("Invite email"))
        draft.pickTask(id: UUID(), title: "Invite email")
        #expect(draft.text == "Check this ")
        #expect(draft.sendableText == "Check this")
        draft.text = String(repeating: "a", count: 4_001)
        #expect(draft.sendableText == nil)
        draft.text = " \n "
        #expect(draft.sendableText == nil)
    }

    @Test("FR-126 and FR-132 store distinct seat ids and leave typed names as text")
    func pickedSeatIDs() {
        var draft = MentionDraft()
        draft.text = "Hello @Agent"
        #expect(draft.query == .agent("Agent"))
        #expect(draft.seatIDs.isEmpty)
        let first = UUID()
        draft.pickAgent(id: first, name: "Agent")
        for _ in 0..<6 { draft.pickAgent(id: UUID(), name: "Agent") }
        draft.pickAgent(id: first, name: "Renamed")
        #expect(draft.seatIDs.count == 5)
        #expect(draft.seatIDs.first == first)
        #expect(draft.sendableText == "Hello")
    }

    @Test("FR-130 waiting reaches ten minutes and never becomes Ask again by itself")
    func waitingAndRearm() throws {
        let start = Date(timeIntervalSince1970: 0)
        let seat = UUID()
        let attempt = UUID()
        let waiting = try status(seat: seat, canAskAgain: false, opening: start)
        let rearmed = try status(seat: seat, canAskAgain: true, opening: start, latestAttempt: attempt)
        #expect(waiting.latestAttemptID == nil)
        #expect(rearmed.latestAttemptID == attempt)
        #expect(MentionDisplay(status: waiting, now: start + 599, name: "Claude").action == nil)
        #expect(MentionDisplay(status: waiting, now: start + 600, name: "Claude").action == .askAnother)
        #expect(MentionDisplay(status: rearmed, now: start + 10, name: "Claude").action == .askAgain)
        #expect(MentionDisplay(status: rearmed, now: start + 600, name: "Claude").action == .askAgain)
    }

    @Test("FR-128 an attempt that failed at once shows the ended reply and Ask again, not the reply line")
    func failedAttempt() throws {
        let start = Date(timeIntervalSince1970: 0)
        let data = Data("""
        {"id":"\(UUID())","seat_id":"\(UUID())","seat_name":"Claude","state":"waiting",
        "opened_at":"\(start.ISO8601Format())","closed_at":null,"latest_attempt_id":"\(UUID())",
        "ending":"failed","agent_state":"idle","can_reply":true,"can_ask_again":true}
        """.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let failed = try decoder.decode(OwnerMentionStatus.self, from: data)
        #expect(failed.ending == .failed)
        let display = MentionDisplay(status: failed, now: start + 30, name: "an agent")
        #expect(display.action == .askAgain)
        #expect(display.line == "Claude’s reply ended.")
        #expect(display.canWithdraw)
    }

    @Test("FR-130 keeps the name of a withdrawn mention after its seat is removed")
    func withdrawnSeatName() {
        let status = OwnerMentionStatus(id: UUID(), seatID: UUID(), state: .withdrawn,
                                        openedAt: .now, canReply: false, seatName: "Claude")
        let display = MentionDisplay(status: status, now: .now, name: "an agent")
        #expect(display.line == "Claude’s mention was withdrawn.")
        #expect(!display.canWithdraw)
    }

    private func status(
        seat: UUID, canAskAgain: Bool, opening: Date, latestAttempt: UUID? = nil
    ) throws -> OwnerMentionStatus {
        let attempt = latestAttempt.map { #", "latest_attempt_id":"\#($0)""# } ?? ""
        let data = Data("""
        {"id":"\(UUID())","seat_id":"\(seat)","state":"waiting",
        "opened_at":"\(opening.ISO8601Format())","closed_at":null,
        "ending":"interrupted","agent_state":"paused","can_reply":true,"can_ask_again":\(canAskAgain)\(attempt)}
        """.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(OwnerMentionStatus.self, from: data)
    }
}
