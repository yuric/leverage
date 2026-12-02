import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

/// The Analytics section's model (FR-155 to FR-169): what each read asks
/// for, how the answer reads, and where a count leads.
@MainActor
@Suite("Analytics model")
struct AnalyticsModelTests {
    private typealias F = AnalyticsFixtures

    private func model(
        _ owner: FakeOwnerAPI, figures: Analytics? = nil, opened: Locked<[UUID]> = Locked([])
    ) throws -> AnalyticsModel {
        let answer = try figures ?? F.figures()
        owner.script {
            $0.analytics = { _, _, _ in answer }
            $0.analyticsTasks = { _, _, _, _, _ in try F.taskList() }
        }
        return AnalyticsModel(
            api: owner, timeZone: F.losAngeles, locale: F.usEnglish, openTask: { id in opened.update { $0.append(id) } })
    }

    private func loaded(_ changes: [F.Change] = []) async throws -> AnalyticsFigures {
        let model = try model(FakeOwnerAPI(), figures: F.figures(changes))
        await model.load()
        return try #require(model.figures)
    }

    // MARK: what each read asks for (FR-155)

    @Test("opening reads Last 7 days for All projects with the Mac's time zone, and writes nothing")
    func firstRead() async throws {
        let owner = FakeOwnerAPI()
        let model = try model(owner)
        await model.load()
        #expect(model.state == .loaded)
        #expect(owner.calls.map(\.operation) == [.getAnalytics])
        #expect(owner.calls.first?.query == ["period": "last_7_days", "time_zone": "America/Los_Angeles"])
        #expect(owner.calls.allSatisfy { $0.key == nil && $0.body == nil })
        // The time reads in the Mac's time zone; ICU may put a narrow space before PM.
        #expect(model.readAt?.replacingOccurrences(of: "\u{202F}", with: " ") == "Read at 12:00 PM")
    }

    @Test("the current time zone is the one sent when none is given")
    func currentTimeZone() {
        #expect(AnalyticsModel(api: FakeOwnerAPI()).timeZone == AnalyticsModel.ianaName(of: .current))
    }

    @Test("changing the period or the project reads again with it; choosing the same one does not")
    func choices() async throws {
        let owner = FakeOwnerAPI()
        let model = try model(owner)
        await model.load()
        await model.choose(period: .allTime)
        await model.choose(period: .allTime)
        let project = UUID(uuidString: "00000000-0000-4000-8000-0000000000F1")!
        await model.choose(project: .project(project))
        await model.choose(project: .none)
        await model.refresh()
        #expect(owner.calls.map(\.query) == [
            ["period": "last_7_days", "time_zone": "America/Los_Angeles"],
            ["period": "all_time", "time_zone": "America/Los_Angeles"],
            ["period": "all_time", "time_zone": "America/Los_Angeles", "project_id": project.contractString],
            ["period": "all_time", "time_zone": "America/Los_Angeles", "project_id": "none"],
            ["period": "all_time", "time_zone": "America/Los_Angeles", "project_id": "none"],
        ])
    }

    @Test("the period picker offers the five periods in order, in plain words")
    func periods() {
        #expect(AnalyticsModel.periods.map { AnalyticsCopy.period($0).text } ==
            ["Today", "Last 7 days", "Last 30 days", "Last 90 days", "All time"])
    }

    @Test("a failed read says why in the shell's words and keeps the figures it had")
    func failure() async throws {
        let owner = FakeOwnerAPI()
        let model = try model(owner)
        await model.load()
        owner.script { $0.analytics = { _, _, _ in throw URLError(.timedOut) } }
        await model.refresh()
        #expect(model.state == .failed(.cannotReach))
        #expect(model.figures != nil)

        let fresh = AnalyticsModel(api: owner)
        await fresh.load()
        #expect(fresh.state == .failed(.cannotReach))
        #expect(fresh.figures == nil)
    }

    @Test("an ended sign-in shows the signed-out state")
    func signedOut() async {
        let owner = FakeOwnerAPI()
        owner.script { $0.analytics = { _, _, _ in throw TransportError(code: .unauthenticated, message: "x") } }
        let model = AnalyticsModel(api: owner)
        await model.load()
        #expect(model.state == .signedOut)
    }

    // MARK: how the answer reads

    @Test("the summary shows Done, the median time to Done, the first-review share and reported spend with tokens")
    func summary() async throws {
        let figures = try await loaded()
        #expect(figures.summary.map(\.label) ==
            ["Tasks Done", "Median time to Done", "Done at the first review", "Reported spend"])
        #expect(figures.summary.map(\.value) == ["3", "10 minutes", "67%", "$0.42 reported"])
        #expect(figures.summary[2].detail == "67% · 2 of 3")
        #expect(figures.summary[3].detail == "52,000 tokens")
    }

    @Test("the cards come in the screen's order, each saying how it counts")
    func cardOrder() async throws {
        let figures = try await loaded()
        #expect(figures.cards.map(\.title) == [
            "Throughput", "Where the time went", "Waiting", "Criteria", "Reviews", "Rule checks", "Interruptions",
            "Spend", "By agent", "Outward actions", "Work in progress",
        ])
        #expect(figures.cards.allSatisfy { !$0.counting.isEmpty })
        #expect(figures.card(.workInProgress)?.counting == "As it is now, whatever the period.")
    }

    @Test("step kinds are named in plain words, with their time and share")
    func stepKinds() async throws {
        let time = try #require(try await loaded().card(.time))
        #expect(time.line("kind.build")?.label == "Building")
        #expect(time.line("kind.build")?.value == "50 minutes · 42%")
        #expect(time.line("ideas.idea")?.label == "In Ideas")
        #expect(time.line("total")?.value == "2 hours")
        #expect(time.split.map(\.id) == [.working])
        #expect(AnalyticsCopy.step(.waitReady).text == "Waiting for an agent to start")
        #expect(AnalyticsCopy.step(.waitOwner).text == "Waiting on you")
    }

    @Test("a statistic with nothing to measure shows a dash")
    func dashes() async throws {
        let figures = try await loaded(F.edges)
        #expect(figures.summary[1].value == "—")
        #expect(figures.card(.throughput)?.line("timeToDone")?.value == "Median — · 90th percentile —")
        let words = AnalyticsWords(timeZone: F.losAngeles, locale: F.usEnglish)
        #expect(words.share(nil) == "—")
        #expect(words.duration(nil) == "—")
    }

    @Test("a removed agent and a removed rule keep their names, marked Removed")
    func removed() async throws {
        let figures = try await loaded(F.edges)
        let agent = try #require(figures.card(.agents)?.groups.first)
        #expect(agent.title == "Made-up builder")
        #expect(agent.marker == "Removed")
        let reviewer = try #require(figures.card(.reviews)?.line("byReviewer.\(F.seat.contractString)"))
        #expect(reviewer.marker == "Removed")
        let rule = try #require(figures.card(.ruleChecks)?.groups.first)
        #expect(rule.title == "Every task needs specific details")
        #expect(rule.marker == "Removed")
    }

    @Test("a name the read no longer has reads as removed, and a removed credential as Removed credential")
    func namesGone() {
        let words = AnalyticsWords(timeZone: F.losAngeles, locale: F.usEnglish)
        let seat = try? LeverageJSON.decoder().decode(
            AnalyticsSeatRef.self, from: Data(#"{"seat_id":"\#(F.seat.contractString)","name":null,"removed":true}"#.utf8))
        #expect(seat.map(words.agent) == "Removed agent")
        #expect(seat.map { words.removedMarker($0.removed, named: $0.name) } == .some(nil))
        let credential = try? LeverageJSON.decoder().decode(
            AnalyticsCredentialRef.self, from: Data(#"{"source":"removed_credential","credential_id":null,"name":null}"#.utf8))
        #expect(credential.map(words.credential) == "Removed credential")
        let own = try? LeverageJSON.decoder().decode(
            AnalyticsCredentialRef.self, from: Data(#"{"source":"self_connected","credential_id":null,"name":null}"#.utf8))
        #expect(own.map(words.credential) == "Agents that connect on their own")
    }

    @Test("deleted content shows Content deleted and keeps its figures")
    func contentDeleted() async throws {
        let figures = try await loaded(F.edges)
        let criterion = try #require(figures.card(.criteria)?.lines.first { $0.id.hasPrefix("top.") })
        #expect(criterion.label == "Content deleted")
        #expect(criterion.detail == "Content deleted")
        #expect(criterion.value == "30 minutes")
        let task = try #require(figures.card(.spend)?.line("topTasks.\(F.task.contractString)"))
        #expect(task.label == "Content deleted")
        #expect(task.value == "$0.30 reported · 40,000 tokens")
    }

    @Test("with no ceiling set the recovery says so; with one it counts those above it")
    func ceiling() async throws {
        let none = try await loaded(F.edges)
        #expect(none.card(.interruptions)?.line("recovery.ceiling")?.label == "No ceiling set")
        let set = try await loaded([
            F.Change("interruptions", "recovery", "ceiling_seconds", to: 300),
            F.Change("interruptions", "recovery", "above_ceiling", to: 1),
        ])
        let line = try #require(set.card(.interruptions)?.line("recovery.ceiling"))
        #expect(line.label == "Above the target of 5 minutes")
        #expect(line.value == "1")
    }

    @Test("a figure whose source started after the period's start says Not recorded before its date")
    func notRecordedBefore() async throws {
        let figures = try await loaded()
        #expect(figures.card(.spend)?.notRecordedBefore == "Not recorded before Nov 26")
        #expect(figures.card(.throughput)?.notRecordedBefore == nil)
    }

    @Test("spend says once that logins report tokens only, labels every amount reported, and shows tokens beside it")
    func spend() async throws {
        let spend = try #require(try await loaded().card(.spend))
        #expect(spend.notes == ["Runs on a login report tokens, not spend, so their spend isn't shown."])
        #expect(spend.line("total")?.value == "$0.42 reported · 52,000 tokens")
        #expect(spend.line("byCredential.0")?.value == "$0.00 reported · 40,000 tokens")
        #expect(spend.chart?.title == "Reported spend by day")
        #expect(spend.chart?.bars.map(\.label) == ["Nov 30"])
        let budgets = try #require(spend.groups.first { $0.id == "allTime" })
        #expect(budgets.note == "For all time, not the period.")
        #expect(budgets.lines.first?.value == "$12.50 reported of $50.00")
    }

    @Test("with only logins reporting, the chart shows tokens")
    func tokensChart() async throws {
        let figures = try await loaded([F.Change("spend", "buckets", 0, "spend", to: 0)])
        #expect(figures.card(.spend)?.chart?.title == "Tokens by day")
        #expect(figures.card(.spend)?.chart?.bars.first?.value == 52_000)
    }

    @Test("the throughput chart draws Done as bars and added and cancelled as lines, read out per day")
    func throughputChart() async throws {
        let chart = try #require(try await loaded().card(.throughput)?.chart)
        #expect(chart.title == "Done by day")
        #expect(chart.bars.first?.value == 1)
        #expect(chart.bars.first?.lines == [2, 0])
        #expect(chart.bars.first?.spoken == "Nov 30: 1 Done, 2 added, 0 cancelled")
        let weeks = try await loaded([F.Change("meta", "bucket", to: "week")])
        #expect(weeks.card(.throughput)?.chart?.title == "Done by week")
    }

    @Test("handoffs name the credential left and the one that took over")
    func handoffs() async throws {
        let line = try #require(try await loaded().card(.interruptions)?.line("handoffs.0"))
        #expect(line.label == "Made-up login to Removed credential")
        #expect(line.value == "1")
    }

    @Test("an empty period says so")
    func emptyPeriod() async throws {
        let zero: [F.Change] = [
            F.Change("throughput", "added", to: ["total": 0, "by_owner": 0, "from_gallery": 0, "by_agent": 0]),
            F.Change("throughput", "ready", to: 0), F.Change("throughput", "done", to: 0),
            F.Change("time", "total_seconds", to: 0), F.Change("time", "ideas_seconds", to: 0),
            F.Change("spend", "tokens", to: 0), F.Change("work_in_progress", "tasks", to: 0),
            F.Change("reviews", "passed", to: 0), F.Change("reviews", "failed", to: 0),
        ]
        let empty = try await loaded(zero)
        let full = try await loaded()
        #expect(empty.isEmpty)
        #expect(!full.isEmpty)
    }

    // MARK: where a count leads (FR-169)

    @Test("every count of tasks opens its figure, with the value it takes; a count of none opens nothing")
    func drills() async throws {
        let figures = try await loaded()
        func drill(_ card: AnalyticsCard.ID, _ line: String) -> AnalyticsDrill? {
            if case .tasks(let drill) = figures.card(card)?.line(line)?.action { drill } else { nil }
        }
        #expect(drill(.throughput, "added.gallery").map { [$0.figure.rawValue, $0.value] } == ["added", "gallery"])
        #expect(drill(.throughput, "done")?.figure == .done)
        #expect(drill(.throughput, "cancelled") == nil)
        #expect(drill(.time, "kind.build").map { [$0.figure.rawValue, $0.value] } == ["step_kind", "build"])
        #expect(drill(.reviews, "tries.1").map { [$0.figure.rawValue, $0.value] } == ["done_in_rounds", "1"])
        #expect(drill(.reviews, "failedByRule.\(F.rule.contractString)")?.value == F.rule.contractString)
        #expect(drill(.workInProgress, "byKind.build").map { [$0.figure.rawValue, $0.value] } ==
            ["work_in_progress", "build"])
        #expect(drill(.spend, "total")?.figure == .spend)
        #expect(figures.card(.workInProgress)?.line("open.\(F.task.contractString)")?.action == .task(F.task))
        #expect(figures.summary.first?.action == .tasks(AnalyticsDrill(.done, title: "Tasks Done")))
    }

    @Test("a count opens its tasks under the same period, project and time zone, and a task opens its page")
    func drillDown() async throws {
        let owner = FakeOwnerAPI()
        let opened = Locked<[UUID]>([])
        let model = try model(owner, opened: opened)
        await model.choose(period: .last30Days)
        let drill = AnalyticsDrill(.stepKind, "build", title: "Building")
        await model.perform(.tasks(drill))

        #expect(owner.calls.last?.query == [
            "period": "last_30_days", "time_zone": "America/Los_Angeles", "figure": "step_kind", "value": "build",
        ])
        let list = try #require(model.list)
        #expect(list.drill == drill)
        #expect(list.state == .loaded)
        #expect(list.total == "1 task")
        #expect(list.rows == [.init(id: F.task, title: "Made-up task", state: "Done", measure: "1 hour 30 minutes")])

        model.open(task: F.task)
        #expect(opened.value == [F.task])
        #expect(model.list == nil)

        await model.perform(.task(F.task))
        #expect(opened.value == [F.task, F.task])
    }

    @Test("after the pickers change and that read fails, a count still opens under what its figures were read with")
    func drillDownKeepsTheFiguresRead() async throws {
        let owner = FakeOwnerAPI()
        let model = try model(owner)
        await model.load()
        owner.script { $0.analytics = { _, _, _ in throw URLError(.timedOut) } }
        await model.choose(period: .allTime)
        await model.choose(project: .none)
        #expect(model.state == .failed(.cannotReach))
        #expect(model.period == .allTime)

        await model.show(AnalyticsDrill(.done, title: "Done"))
        #expect(owner.calls.last?.query == [
            "period": "last_7_days", "time_zone": "America/Los_Angeles", "figure": "done",
        ])

        let answer = try F.figures()
        owner.script { $0.analytics = { _, _, _ in answer } }
        await model.refresh()
        await model.show(AnalyticsDrill(.done, title: "Done"))
        #expect(owner.calls.last?.query == [
            "period": "all_time", "time_zone": "America/Los_Angeles", "project_id": "none", "figure": "done",
        ])
    }

    @Test("a time zone with no IANA name is sent as UTC, Etc/GMT at a whole hour, or a known zone at its offset")
    func ianaTimeZone() throws {
        let known = Set(TimeZone.knownTimeZoneIdentifiers)
        #expect(AnalyticsModel.ianaName(of: F.losAngeles) == "America/Los_Angeles")
        let zero = try #require(TimeZone(secondsFromGMT: 0))
        let plusOne = try #require(TimeZone(secondsFromGMT: 3600))
        let minusFive = try #require(TimeZone(secondsFromGMT: -5 * 3600))
        let halfHour = try #require(TimeZone(secondsFromGMT: 19800))
        #expect(!known.contains(plusOne.identifier))
        #expect(AnalyticsModel.ianaName(of: zero, known: []) == "UTC")
        #expect(AnalyticsModel.ianaName(of: plusOne) == "Etc/GMT-1")
        #expect(AnalyticsModel.ianaName(of: minusFive) == "Etc/GMT+5")
        let india = AnalyticsModel.ianaName(of: halfHour)
        #expect(known.contains(india))
        #expect(TimeZone(identifier: india)?.secondsFromGMT() == 19800)
        #expect(AnalyticsModel.ianaName(of: halfHour, known: []) == "UTC")
        let model = AnalyticsModel(api: FakeOwnerAPI(), timeZone: plusOne)
        #expect(model.timeZone == "Etc/GMT-1")
    }

    @Test("a task list shows deleted titles and spend measures as reported, and a failed read says why")
    func listRows() async throws {
        let owner = FakeOwnerAPI()
        let model = try model(owner)
        let deleted = try F.taskList([
            F.Change("tasks", 0, "task", "title", to: NSNull()),
            F.Change("tasks", 0, "task", "content_deleted", to: true),
            F.Change("tasks", 0, "seconds", to: NSNull()),
            F.Change("tasks", 0, "tokens", to: 900), F.Change("tasks", 0, "spend", to: 0.25),
            F.Change("total", to: 3),
        ])
        owner.script { $0.analyticsTasks = { _, _, _, _, _ in deleted } }
        await model.show(AnalyticsDrill(.spend, title: "Reported spend"))
        #expect(model.list?.rows.first?.title == "Content deleted")
        #expect(model.list?.rows.first?.measure == "$0.25 reported · 900 tokens")
        #expect(model.list?.total == "3 tasks")

        owner.script { $0.analyticsTasks = { _, _, _, _, _ in throw TransportError(code: .notFound, message: "x") } }
        await model.show(AnalyticsDrill(.done, title: "Done"))
        #expect(model.list?.state == .failed(.transportNotFound))
        model.closeList()
        #expect(model.list == nil)
    }
}
