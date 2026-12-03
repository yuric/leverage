import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

private typealias Fixtures = TaskScreenFixtures

/// Release acceptance: the task page shows steps that sum to the task's
/// lifetime to within one second, with Time in Ideas apart (PRD Rules for
/// steps, rules 6 and 7). Where Time in Ideas ends is the server's
/// (`ideas_seconds`, the analytics read's split, tested in the API's
/// task_timeline_ideas_test.rb); the page adds the parts up and words them.
@MainActor
@Suite("Task page step times")
struct TaskPageStepTimesTests {
    private let taskID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
    private let start = Fixtures.date(19, 0)

    /// A step from `from` to `to` seconds after the start (nil: open), with
    /// `ideas` seconds of it in Time in Ideas, as the server sends it.
    private struct Step {
        let kind: StepKind
        let from: Double
        let to: Double?
        let ideas: Double
        /// The open step's length, measured to the page's as_of, or a
        /// closed step's seconds exactly as the server sends them.
        let length: Double?

        init(_ kind: StepKind, _ from: Double, _ to: Double, ideas: Double = 0, seconds: Double? = nil) {
            (self.kind, self.from, self.to, self.ideas, length) = (kind, from, to, ideas, seconds)
        }

        init(_ kind: StepKind, _ from: Double, openFor: Double, ideas: Double = 0) {
            (self.kind, self.from, self.to, self.ideas, length) = (kind, from, nil, ideas, openFor)
        }
    }

    /// One case: the task's log and steps, and what the Timing section must say.
    private struct Case {
        let name: String
        let addedTo: String
        let promotedAt: Double?
        let steps: [Step]
        let lifetime: Double?
        let rows: [String]
        let openRows: [Bool]
        let beforeIdeas: String?
        /// Each row in Ideas as "<kind> <time>", with " so far" when open.
        let ideaRows: [String]
        let total: String

        init(
            _ name: String, addedTo: String = "backlog", promotedAt: Double? = nil, steps: [Step], lifetime: Double? = nil,
            rows: [String], openRows: [Bool]? = nil, beforeIdeas: String? = nil, ideaRows: [String] = [],
            total: String
        ) {
            (self.name, self.addedTo, self.promotedAt, self.steps, self.lifetime) = (name, addedTo, promotedAt, steps, lifetime)
            (self.rows, self.beforeIdeas, self.ideaRows, self.total) = (rows, beforeIdeas, ideaRows, total)
            self.openRows = openRows ?? rows.map { _ in false }
        }
    }

    private static let hour = 3600.0

    /// Every case of the API's Analytics tests that measures a task's Time
    /// in Ideas or total (analytics_test.rb "one task: step time by kind
    /// equals its Timing section..." and "a step across the period's
    /// start..."), the cases the API's task_timeline_ideas_test.rb adds, and
    /// the two reviews' cases.
    private static let cases: [Case] = [
        Case(
            "analytics one task: a hold inside Ideas is Time in Ideas, 5 hours after promotion", addedTo: "ideas",
            promotedAt: 3 * hour,
            steps: [
                Step(.idea, 0, hour, ideas: hour), Step(.waitOwner, hour, 2 * hour, ideas: hour),
                Step(.idea, 2 * hour, 3 * hour, ideas: hour), Step(.waitContract, 3 * hour, 4 * hour),
                Step(.build, 4 * hour, 5 * hour), Step(.build, 5 * hour, 6 * hour), Step(.waitReview, 6 * hour, 7 * hour),
                Step(.review, 7 * hour, 8 * hour),
            ],
            rows: ["1 hour", "1 hour", "1 hour", "1 hour", "1 hour"], beforeIdeas: "3 hours",
            ideaRows: ["idea 1 hour", "wait_owner 1 hour", "idea 1 hour"], total: "5 hours"),
        Case(
            "analytics open step: a task added to Backlog, its open step measured to the read",
            steps: [Step(.waitContract, 0, 36 * hour), Step(.build, 36 * hour, openFor: 143 * hour)],
            rows: ["36 hours", "143 hours"], openRows: [false, true], total: "179 hours"),
        Case(
            "a hold open across the promotion is split at it", addedTo: "ideas", promotedAt: 2 * hour,
            steps: [Step(.idea, 0, hour, ideas: hour), Step(.waitOwner, hour, openFor: 3 * hour, ideas: hour)],
            rows: ["2 hours"], openRows: [true], beforeIdeas: "2 hours", ideaRows: ["idea 1 hour", "wait_owner 1 hour"],
            total: "2 hours"),
        Case(
            "an idea never promoted is all Time in Ideas, a hold included", addedTo: "ideas",
            steps: [Step(.idea, 0, hour, ideas: hour), Step(.waitOwner, hour, openFor: hour, ideas: hour)],
            rows: [], beforeIdeas: "2 hours so far", ideaRows: ["idea 1 hour", "wait_owner 1 hour so far"],
            total: "0 seconds"),
        Case(
            "a task added to Backlog has no Time in Ideas, its hold included",
            steps: [Step(.waitContract, 0, hour), Step(.waitOwner, hour, openFor: hour)],
            rows: ["1 hour", "1 hour"], openRows: [false, true], total: "2 hours"),
        Case(
            "steps of 0.03, 0.29 and 0.18 s: the rows add up to the 0.5 s lifetime's whole second",
            steps: [
                Step(.build, 0, 0.03, seconds: 0.03), Step(.build, 0.03, 0.32, seconds: 0.29),
                Step(.build, 0.32, 0.5, seconds: 0.18),
            ],
            lifetime: 0.5,
            rows: ["0 seconds", "0 seconds", "1 second"], total: "1 second"),
        Case(
            "a closed 61.6 s step and an open one at 10.7 s: the closed row keeps its 62 s",
            steps: [Step(.build, 0, 61.6), Step(.build, 61.6, openFor: 10.7)],
            rows: ["1 minute 2 seconds", "10 seconds"], openRows: [false, true], total: "1 minute 12 seconds"),
        Case(
            "five steps of 0.4 s add up to the total's 2 s",
            steps: (0..<5).map { Step(.build, Double($0) * 0.4, Double($0 + 1) * 0.4) },
            rows: ["0 seconds", "1 second", "0 seconds", "1 second", "0 seconds"], total: "2 seconds"),
        Case(
            "steps of 90, 45, 3700 and 120 s keep their seconds",
            steps: [
                Step(.draft, 0, 90), Step(.check, 90, 135), Step(.waitReady, 135, 3835),
                Step(.build, 3835, openFor: 120),
            ],
            rows: ["1 minute 30 seconds", "45 seconds", "1 hour 1 minute 40 seconds", "2 minutes"],
            openRows: [false, false, false, true], total: "1 hour 5 minutes 55 seconds"),
        Case(
            "ten pairs of 0.5 s building and 0.5 s waiting: 5 s of each kind, as Analytics counts them",
            steps: (0..<20).map { Step($0.isMultiple(of: 2) ? .build : .waitReady, Double($0) * 0.5, Double($0 + 1) * 0.5) },
            rows: (0..<20).map { ($0 / 2).isMultiple(of: 2) ? "1 second" : "0 seconds" }, total: "10 seconds"),
    ]

    /// "1 hour 1 minute 40 seconds" read back as seconds.
    private static func seconds(_ text: String) -> Int {
        let parts = text.split(separator: " ")
        return stride(from: 0, to: parts.count - 1, by: 2).reduce(0) { total, at in
            let count = Int(parts[at]) ?? 0
            switch parts[at + 1].prefix(3) {
            case "hou": return total + count * 3600
            case "min": return total + count * 60
            default: return total + count
            }
        }
    }

    private func page(_ testCase: Case) -> TaskPage {
        let steps = testCase.steps.map { step in
            let opened = start.addingTimeInterval(step.from)
            let seconds = step.length ?? step.to.map { $0 - step.from } ?? 0
            return TaskStepRow(
                kind: step.kind, stepClass: .working, openedAt: opened,
                closedAt: step.to.map { start.addingTimeInterval($0) }, seconds: seconds, ideasSeconds: step.ideas)
        }
        var events = [
            EventRecord(
                id: UUID(), workspaceID: UUID(), seq: 1, at: start, type: .taskCreated, actorKind: .owner, taskID: taskID,
                payload: ["state": .string(testCase.addedTo)])
        ]
        if let promotedAt = testCase.promotedAt {
            events.append(
                EventRecord(
                    id: UUID(), workspaceID: UUID(), seq: 2, at: start.addingTimeInterval(promotedAt), type: .taskPromoted,
                    actorKind: .owner, taskID: taskID))
        }
        return Fixtures.checkedPage(
            Fixtures.summary(.working, id: taskID), steps: steps, lifetime: testCase.lifetime, events: events)
    }

    private func timing(_ page: TaskPage) async throws -> TimingContent {
        let owner = FakeOwnerAPI()
        owner.script { $0.task = { _ in page } }
        let model = TaskPageModel(taskID: taskID, api: owner, noteRead: { _ in })
        await model.load()
        return try #require(model.timing)
    }

    @Test("each case's rows, Before it left Ideas and Total are exactly as the server's split and the rules say")
    func everyCase() async throws {
        for testCase in Self.cases {
            let timing = try await timing(page(testCase))
            #expect(timing.rows.map(\.durationText) == testCase.rows, "\(testCase.name)")
            #expect(timing.rows.map(\.isOpen) == testCase.openRows, "\(testCase.name)")
            let before = timing.beforeIdeas.map { $0.durationText + ($0.isOpen ? " so far" : "") }
            #expect(before == testCase.beforeIdeas, "\(testCase.name)")
            #expect(
                timing.ideaRows.map { "\($0.kind.rawValue) \($0.durationText)\($0.isOpen ? " so far" : "")" }
                    == testCase.ideaRows, "\(testCase.name)")
            #expect(timing.totalText == testCase.total, "\(testCase.name)")
            // FR-169: each kind's rows, after Ideas and in Ideas, are within a
            // second of that kind's time, as the server's split gives it.
            for (shown, ideas) in [(timing.rows, false), (timing.ideaRows, true)] {
                var actual: [StepKind: Double] = [:]
                for step in testCase.steps {
                    let length = step.length ?? (step.to! - step.from)
                    actual[step.kind, default: 0] += ideas ? step.ideas : length - step.ideas
                }
                for (kind, seconds) in actual where seconds > 0 {
                    let listed = shown.filter { $0.kind == kind }.reduce(0) { $0 + Self.seconds($1.durationText) }
                    #expect(abs(Double(listed) - seconds) < 1, "\(testCase.name): \(kind) \(listed) against \(seconds)")
                }
            }
        }
    }

    @Test("a step reads ideas_seconds when the server sends it, and nil when it does not")
    func decodesTheSplit() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        func step(_ extra: String) throws -> TaskStepRow {
            let json = """
                {"kind": "wait_owner", "step_class": "waiting", "round": 0, "opened_at": "2026-01-01T00:00:00Z",
                 "closed_at": null, "seconds": 10800.5,\(extra) "subject_kind": null, "subject_id": null,
                 "seat_id": null, "cause_kind": null, "cause_rule_id": null}
                """
            return try decoder.decode(TaskStepRow.self, from: Data(json.utf8))
        }
        #expect(try step(#" "ideas_seconds": 3600.25,"#).ideasSeconds == 3600.25)
        #expect(try step("").ideasSeconds == nil)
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
