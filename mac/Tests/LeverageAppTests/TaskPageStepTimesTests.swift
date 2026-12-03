import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

private typealias Fixtures = TaskScreenFixtures

/// Release acceptance: the task page shows steps that sum to the task's
/// lifetime to within one second. What the owner sees must add up, not only
/// the numbers behind it.
@MainActor
@Suite("Task page step times")
struct TaskPageStepTimesTests {
    private let taskID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!

    /// "1 hour 1 minute 40 seconds" read back as seconds.
    private func seconds(_ text: String) -> Int {
        let parts = text.split(separator: " ")
        var total = 0
        for i in stride(from: 0, to: parts.count - 1, by: 2) {
            let n = Int(parts[i]) ?? 0
            switch parts[i + 1].prefix(3) {
            case "hou": total += n * 3600
            case "min": total += n * 60
            default: total += n
            }
        }
        return total
    }

    @Test("the displayed step times add up to the displayed total within one second")
    func displayedTimesAddUp() async throws {
        let timing = try await timing([
            Fixtures.step(.draft, .working, seconds: 90),
            Fixtures.step(.check, .ruleCheck, seconds: 45),
            Fixtures.step(.waitReady, .waiting, seconds: 3700),
            Fixtures.step(.build, seconds: 120, open: true),
        ])
        let shown = timing.rows.reduce(0) { $0 + seconds($1.durationText) }
        #expect(abs(shown - seconds(timing.totalText)) <= 1)
        #expect(abs(seconds(timing.totalText) - Int(timing.totalSeconds)) <= 1)
        #expect(timing.totalText == "1 hour 5 minutes 55 seconds")
    }

    /// Closed steps laid end to end from a start, then one more of `last` seconds, open or not.
    private func chain(_ lengths: [Double], openLast: Bool = false, from start: Date = Fixtures.date(19, 0)) -> [TaskStepRow] {
        var at = start
        return lengths.enumerated().map { index, length in
            defer { at = at.addingTimeInterval(length) }
            let isOpen = openLast && index == lengths.count - 1
            return TaskStepRow(
                kind: .build, stepClass: .working, openedAt: at, closedAt: isOpen ? nil : at.addingTimeInterval(length),
                seconds: length)
        }
    }

    private func timing(_ steps: [TaskStepRow], events: [EventRecord] = []) async throws -> TimingContent {
        let owner = FakeOwnerAPI()
        let page = Fixtures.checkedPage(Fixtures.summary(.working, id: taskID), steps: steps, events: events)
        owner.script { $0.task = { _ in page } }
        let model = TaskPageModel(taskID: taskID, api: owner, noteRead: { _ in })
        await model.load()
        return try #require(model.timing)
    }

    @Test("five steps of 0.4 seconds show rows that add up to the 2 seconds of the total")
    func fractionalTimesAddUp() async throws {
        let timing = try await timing(chain([0.4, 0.4, 0.4, 0.4, 0.4]))
        let shown = timing.rows.reduce(0) { $0 + seconds($1.durationText) }
        #expect(seconds(timing.totalText) == 2)
        #expect(shown == 2)
    }

    @Test("a closed step reads the same on every refresh while the open step grows")
    func closedRowsAreStable() async throws {
        // A closed step of 61.6 s, then an open one that has run 10.1 s, then 14.3 s.
        let early = try await timing(chain([61.6, 10.1], openLast: true))
        let later = try await timing(chain([61.6, 14.3], openLast: true))
        #expect(early.rows[0].durationText == later.rows[0].durationText)
        #expect(early.rows[1].durationText != later.rows[1].durationText)
        #expect(seconds(early.totalText) == 72)
        #expect(seconds(later.totalText) == 76)
        #expect(seconds(early.rows[0].durationText) + seconds(early.rows[1].durationText) == 72)
        #expect(seconds(later.rows[0].durationText) + seconds(later.rows[1].durationText) == 76)
    }

    @Test("a hold inside Ideas stays in Before it left Ideas, not in the total")
    func holdInIdeasIsNotInTheTotal() async throws {
        // Ideas 0-1 h, an owner hold 1-2 h, Ideas 2-3 h, promoted at 3 h, then 5 hours of work.
        let start = Fixtures.date(19, 0)
        func step(_ kind: StepKind, _ from: Double, _ to: Double) -> TaskStepRow {
            TaskStepRow(
                kind: kind, stepClass: .working, openedAt: start.addingTimeInterval(from * 3600),
                closedAt: start.addingTimeInterval(to * 3600), seconds: (to - from) * 3600)
        }
        let promoted = EventRecord(
            id: UUID(), workspaceID: UUID(), seq: 5, at: start.addingTimeInterval(3 * 3600), type: .taskPromoted,
            actorKind: .owner, taskID: taskID)
        let timing = try await timing(
            [step(.idea, 0, 1), step(.waitOwner, 1, 2), step(.idea, 2, 3), step(.waitContract, 3, 4), step(.build, 4, 8)],
            events: [promoted])
        #expect(timing.totalText == "5 hours")
        #expect(timing.beforeIdeas?.durationText == "3 hours")
        #expect(timing.rows.map(\.kind) == [.waitContract, .build])
    }

    @Test("other screens keep the shorter wording")
    func sharedWordingUnchanged() {
        #expect(DurationWords.text(seconds: 90) == "1 minute")
        #expect(DurationWords.text(seconds: 3700) == "1 hour 1 minute")
        #expect(DurationWords.text(seconds: 3955) == "1 hour 5 minutes")
        #expect(DurationWords.text(seconds: 45) == "45 seconds")
        #expect(DurationWords.text(seconds: 90, showingSeconds: true) == "1 minute 30 seconds")
        #expect(DurationWords.text(seconds: 3700, showingSeconds: true) == "1 hour 1 minute 40 seconds")
        #expect(DurationWords.text(seconds: 3600, showingSeconds: true) == "1 hour")
        #expect(DurationWords.text(seconds: 0, showingSeconds: true) == "0 seconds")
    }
}
