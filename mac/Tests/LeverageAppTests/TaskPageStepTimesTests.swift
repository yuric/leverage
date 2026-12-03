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

    private func timing(_ steps: [TaskStepRow]) async throws -> TimingContent {
        let owner = FakeOwnerAPI()
        let page = Fixtures.checkedPage(Fixtures.summary(.working, id: taskID), steps: steps)
        owner.script { $0.task = { _ in page } }
        let model = TaskPageModel(taskID: taskID, api: owner, noteRead: { _ in })
        await model.load()
        return try #require(model.timing)
    }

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

    @Test("fractional step lengths still add up on screen")
    func fractionalTimesAddUp() async throws {
        let timing = try await timing([
            Fixtures.step(.draft, .working, seconds: 0.6),
            Fixtures.step(.check, .ruleCheck, seconds: 0.6),
            Fixtures.step(.waitReady, .waiting, seconds: 0.6),
            Fixtures.step(.build, seconds: 100.7, open: true),
        ])
        let shown = timing.rows.reduce(0) { $0 + seconds($1.durationText) }
        #expect(abs(shown - seconds(timing.totalText)) <= 1)
        #expect(abs(seconds(timing.totalText) - Int(timing.totalSeconds.rounded())) <= 1)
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
