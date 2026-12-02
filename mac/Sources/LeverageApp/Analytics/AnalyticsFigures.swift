import Foundation
import LeverageKit

/// What a counted line opens (FR-169): the tasks behind a figure, or one task.
enum AnalyticsAction: Equatable, Hashable, Sendable {
    case tasks(AnalyticsDrill)
    case task(UUID)
}

/// The tasks behind one figure: what `get_analytics` is asked with `figure`
/// and `value`, and the heading the list shows.
struct AnalyticsDrill: Equatable, Hashable, Sendable {
    let figure: AnalyticsFigure
    let value: String?
    let title: String

    init(_ figure: AnalyticsFigure, _ value: String? = nil, title: String) {
        self.figure = figure
        self.value = value
        self.title = title
    }
}

/// One line of a card: a label, its figure, and what it opens, if anything.
struct AnalyticsLine: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let value: String
    /// "Removed" beside an agent, a rule or a credential that is gone.
    var marker: String?
    /// A second line under the label: a task's title beside a criterion.
    var detail: String?
    var action: AnalyticsAction?
}

/// A titled run of lines within a card.
struct AnalyticsGroup: Identifiable, Equatable, Sendable {
    let id: String
    let title: String?
    var marker: String?
    /// How this group counts when it differs from its card's (budgets are for all time).
    var note: String?
    var lines: [AnalyticsLine]
}

/// One bar of a chart by day or week, with its lines' values and what
/// VoiceOver reads for it.
struct AnalyticsBar: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let value: Double
    let lines: [Double]
    let spoken: String
}

struct AnalyticsChart: Equatable, Sendable {
    let title: String
    var legend: String?
    let bars: [AnalyticsBar]
}

/// One part of the bar that splits task time into its classes.
struct AnalyticsSplitPart: Identifiable, Equatable, Sendable {
    let id: StepClass
    let label: String
    let share: Double
}

/// One figure group of the response, in the owner's words.
struct AnalyticsCard: Identifiable, Equatable, Sendable {
    enum ID: String, CaseIterable, Sendable {
        case throughput, time, waiting, criteria, reviews, ruleChecks, interruptions, spend, agents
        case outwardActions, workInProgress
    }

    let id: ID
    let title: String
    /// How the card's figures count against the period (FR-156).
    let counting: String
    /// "Not recorded before 20 Nov" when its source started after the period's start (FR-155).
    var notRecordedBefore: String?
    var notes: [String] = []
    var chart: AnalyticsChart?
    var split: [AnalyticsSplitPart] = []
    var groups: [AnalyticsGroup]

    /// Every line of the card, in order.
    var lines: [AnalyticsLine] { groups.flatMap(\.lines) }

    func line(_ id: String) -> AnalyticsLine? { lines.first { $0.id == id } }
}

/// One of the four numbers above the cards.
struct AnalyticsTile: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let value: String
    var detail: String?
    var action: AnalyticsAction?
}

/// How figures read: durations in words, a dash for a statistic with
/// nothing to measure, shares as percentages, amounts as reported dollars,
/// and dates in the Mac's time zone.
struct AnalyticsWords: Sendable {
    let timeZone: TimeZone
    let locale: Locale

    var dash: String { AnalyticsCopy.dash.text }

    func duration(_ seconds: Double?) -> String {
        guard let seconds else { return dash }
        return DurationWords.text(seconds: Int(seconds.rounded()))
    }

    func count(_ value: Int) -> String {
        value.formatted(.number.locale(locale))
    }

    func share(_ value: Double?) -> String {
        guard let value else { return dash }
        return value.formatted(.percent.precision(.fractionLength(0)).locale(locale))
    }

    func dollars(_ amount: Decimal) -> String {
        amount.formatted(.currency(code: "USD").precision(.fractionLength(2)).locale(locale))
    }

    func reported(_ amount: Decimal) -> String {
        AnalyticsCopy.reported.filled(["amount": dollars(amount)])
    }

    /// Every amount says "reported", and tokens show beside every spend (FR-164).
    func spend(_ amount: Decimal, tokens: Int) -> String {
        AnalyticsCopy.reportedWithTokens.filled(["amount": dollars(amount), "count": count(tokens)])
    }

    func durations(_ set: AnalyticsDurations) -> String {
        AnalyticsCopy.medianAndP90.filled(["median": duration(set.medianSeconds), "p90": duration(set.p90Seconds)])
    }

    func day(_ date: Date) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, timeZone: timeZone)
        style = style.day().month(.abbreviated)
        return date.formatted(style)
    }

    func clock(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone))
    }

    /// A bucket's first day, `YYYY-MM-DD` in the time zone, as "Nov 30".
    func bucket(_ start: String) -> String {
        let parts = start.split(separator: "-").compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard parts.count == 3,
              let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        else { return start }
        return day(date)
    }

    func notRecorded(_ date: Date?) -> String? {
        date.map { AnalyticsCopy.notRecordedBefore.filled(["date": day($0)]) }
    }

    func task(_ task: AnalyticsTaskRef) -> String {
        if task.contentDeleted { return AnalyticsCopy.contentDeleted.text }
        return task.title ?? AnalyticsCopy.contentDeleted.text
    }

    func project(_ project: AnalyticsProjectRef) -> String {
        guard project.projectID != nil else { return AnalyticsCopy.noProject.text }
        if project.contentDeleted { return AnalyticsCopy.contentDeleted.text }
        return project.name ?? AnalyticsCopy.contentDeleted.text
    }

    func agent(_ seat: AnalyticsSeatRef) -> String {
        seat.name ?? AnalyticsCopy.removedAgent.text
    }

    func rule(_ rule: AnalyticsRuleRef) -> String {
        rule.name ?? AnalyticsCopy.removedRule.text
    }

    func credential(_ credential: AnalyticsCredentialRef) -> String {
        switch credential.source {
        case .selfConnected: AnalyticsCopy.selfConnected.text
        case .removedCredential: AnalyticsCopy.removedCredential.text
        case .credential: credential.name ?? AnalyticsCopy.unnamedCredential.text
        }
    }

    /// "Removed" beside a name that is still shown; nil when the name
    /// already says so or nothing was removed.
    func removedMarker(_ removed: Bool, named name: String?) -> String? {
        removed && name != nil ? AnalyticsCopy.removed.text : nil
    }
}

/// The response in the owner's words: the four summary numbers and one
/// card per figure group, in the order the PRD's screen gives them.
struct AnalyticsFigures: Equatable, Sendable {
    let summary: [AnalyticsTile]
    let cards: [AnalyticsCard]
    /// True when the period has nothing to show at all.
    let isEmpty: Bool

    func card(_ id: AnalyticsCard.ID) -> AnalyticsCard? { cards.first { $0.id == id } }

    init(_ figures: Analytics, words: AnalyticsWords) {
        let builder = Builder(figures: figures, words: words)
        summary = builder.summary()
        cards = [
            builder.throughput(), builder.time(), builder.waiting(), builder.criteria(), builder.reviews(),
            builder.ruleChecks(), builder.interruptions(), builder.spend(), builder.agents(),
            builder.outwardActions(), builder.workInProgress(),
        ]
        let t = figures.throughput
        isEmpty = t.added.total == 0 && t.ready == 0 && t.done == 0 && t.cancelled == 0
            && figures.time.totalSeconds == 0 && figures.time.ideasSeconds == 0 && figures.spend.tokens == 0
            && figures.workInProgress.tasks == 0 && figures.reviews.passed + figures.reviews.failed == 0
    }
}

private struct Builder {
    let figures: Analytics
    let words: AnalyticsWords

    private func line(
        _ id: String, _ label: AnalyticsCopy, _ value: String, drill: AnalyticsFigure? = nil, _ drillValue: String? = nil
    ) -> AnalyticsLine {
        line(id, label.text, value, drill: drill, drillValue)
    }

    private func line(
        _ id: String, _ label: String, _ value: String, drill: AnalyticsFigure? = nil, _ drillValue: String? = nil
    ) -> AnalyticsLine {
        AnalyticsLine(
            id: id, label: label, value: value,
            action: drill.map { .tasks(AnalyticsDrill($0, drillValue, title: label)) })
    }

    private func count(
        _ id: String, _ label: AnalyticsCopy, _ value: Int, drill: AnalyticsFigure? = nil, _ drillValue: String? = nil
    ) -> AnalyticsLine {
        // A count of nothing opens nothing.
        line(id, label, words.count(value), drill: value > 0 ? drill : nil, drillValue)
    }

    private func group(_ id: String, _ title: AnalyticsCopy? = nil, _ lines: [AnalyticsLine]) -> AnalyticsGroup {
        AnalyticsGroup(id: id, title: title?.text, lines: lines)
    }

    /// A group that says "None in this period." when it has no lines.
    private func listGroup(_ id: String, _ title: AnalyticsCopy, _ lines: [AnalyticsLine]) -> AnalyticsGroup {
        group(id, title, lines.isEmpty ? [line("\(id).none", AnalyticsCopy.noneInPeriod.text, "")] : lines)
    }

    func summary() -> [AnalyticsTile] {
        let t = figures.throughput
        let first = figures.reviews.doneAtFirstReview
        let spend = figures.spend
        return [
            AnalyticsTile(
                id: "done", label: AnalyticsCopy.summaryDone.text, value: words.count(t.done),
                action: t.done > 0 ? .tasks(AnalyticsDrill(.done, title: AnalyticsCopy.summaryDone.text)) : nil),
            AnalyticsTile(
                id: "median", label: AnalyticsCopy.summaryMedian.text, value: words.duration(t.timeToDone.medianSeconds)),
            AnalyticsTile(
                id: "firstReview", label: AnalyticsCopy.summaryFirstReview.text, value: words.share(first.share),
                detail: first.of > 0 ? AnalyticsCopy.shareOf.filled([
                    "share": words.share(first.share), "count": words.count(first.tasks), "total": words.count(first.of),
                ]) : nil,
                action: first.tasks > 0
                    ? .tasks(AnalyticsDrill(.doneAtFirstReview, title: AnalyticsCopy.summaryFirstReview.text)) : nil),
            AnalyticsTile(
                id: "spend", label: AnalyticsCopy.summarySpend.text, value: words.reported(spend.spend),
                detail: AnalyticsCopy.tokens.filled(["count": words.count(spend.tokens)]),
                action: spend.tokens > 0 || spend.spend > 0
                    ? .tasks(AnalyticsDrill(.spend, title: AnalyticsCopy.summarySpend.text)) : nil),
        ]
    }

    private func chartTitle(day: AnalyticsCopy, week: AnalyticsCopy) -> String {
        figures.meta.bucket == .day ? day.text : week.text
    }

    func throughput() -> AnalyticsCard {
        let t = figures.throughput
        let bars = t.buckets.map { bucket in
            let date = words.bucket(bucket.start)
            return AnalyticsBar(
                id: bucket.start, label: date, value: Double(bucket.done),
                lines: [Double(bucket.added), Double(bucket.cancelled)],
                spoken: AnalyticsCopy.chartBar.filled([
                    "date": date, "done": words.count(bucket.done), "added": words.count(bucket.added),
                    "cancelled": words.count(bucket.cancelled),
                ]))
        }
        return AnalyticsCard(
            id: .throughput, title: AnalyticsCopy.throughput.text, counting: AnalyticsCopy.countsEvents.text,
            notRecordedBefore: words.notRecorded(t.notRecordedBefore),
            chart: AnalyticsChart(
                title: chartTitle(day: .chartDoneByDay, week: .chartDoneByWeek),
                legend: AnalyticsCopy.chartLegend.text, bars: bars),
            groups: [
                group("added", .added, [
                    count("added.total", .added, t.added.total, drill: .added),
                    count("added.owner", .addedByYou, t.added.byOwner, drill: .added, "owner"),
                    count("added.gallery", .addedFromGallery, t.added.fromGallery, drill: .added, "gallery"),
                    count("added.agent", .addedByAgents, t.added.byAgent, drill: .added, "agent"),
                ]),
                group("moves", nil, [
                    count("ready", .sentToReady, t.ready, drill: .ready),
                    count("done", .done, t.done, drill: .done),
                    count("cancelled", .cancelled, t.cancelled, drill: .cancelled),
                    count("returned", .returnedToBacklog, t.returned, drill: .returned),
                    count("returnedForRework", .sentBackForRework, t.returnedForRework, drill: .returnedForRework),
                    count("released", .letGoByAgent, t.released, drill: .released),
                    count("leaseExpired", .takenBackQuiet, t.leaseExpired, drill: .leaseExpired),
                ]),
                group("durations", nil, [
                    line("timeToDone", .timeToDone, words.durations(t.timeToDone), drill: t.done > 0 ? .done : nil),
                    line(
                        "timeInIdeas", .timeInIdeas, words.durations(t.timeInIdeas),
                        drill: t.timeInIdeas.count > 0 ? .timeInIdeas : nil),
                ]),
            ])
    }

    private func kindLine(_ prefix: String, _ kind: AnalyticsStepKindTime, drill: Bool) -> AnalyticsLine {
        line(
            "\(prefix).\(kind.stepKind.rawValue)", AnalyticsCopy.step(kind.stepKind).text,
            AnalyticsCopy.timeAndShare.filled(["time": words.duration(kind.seconds), "share": words.share(kind.share)]),
            drill: drill && kind.seconds > 0 ? .stepKind : nil, kind.stepKind.rawValue)
    }

    func time() -> AnalyticsCard {
        let time = figures.time
        let classes = time.byClass.map { part in
            line(
                "class.\(part.stepClass.rawValue)", AnalyticsCopy.stepClass(part.stepClass).text,
                AnalyticsCopy.timeAndShare.filled([
                    "time": words.duration(part.seconds), "share": words.share(part.share),
                ]))
        }
        return AnalyticsCard(
            id: .time, title: AnalyticsCopy.time.text, counting: AnalyticsCopy.countsSteps.text,
            notRecordedBefore: words.notRecorded(time.notRecordedBefore),
            split: time.byClass.compactMap { part in
                guard let share = part.share, share > 0 else { return nil }
                return AnalyticsSplitPart(
                    id: part.stepClass, label: AnalyticsCopy.stepClass(part.stepClass).text, share: share)
            },
            groups: [
                group("classes", nil, [line("total", .total, words.duration(time.totalSeconds))] + classes),
                group("kinds", nil, time.byKind.map { kindLine("kind", $0, drill: true) }),
                group("ideas", .ideasApart, [
                    line(
                        "ideas.total", .timeInIdeas, words.duration(time.ideasSeconds),
                        drill: time.ideasSeconds > 0 ? .timeInIdeas : nil),
                ] + time.ideasByKind.map { kindLine("ideas", $0, drill: false) }),
            ])
    }

    func waiting() -> AnalyticsCard {
        let w = figures.waiting
        let q = w.questions
        return AnalyticsCard(
            id: .waiting, title: AnalyticsCopy.waiting.text, counting: AnalyticsCopy.countsSteps.text,
            notRecordedBefore: words.notRecorded(w.notRecordedBefore),
            groups: [
                listGroup("owner", .waitingOnYou, w.owner.map {
                    line("owner.\($0.reason.rawValue)", AnalyticsCopy.reason($0.reason).text, words.duration($0.seconds))
                }),
                listGroup("limit", .waitingForAccount, w.limit.enumerated().map { index, wait in
                    line("limit.\(index)", words.credential(wait.credential), words.duration(wait.seconds))
                }),
                group("ready", .waitingToStart, [
                    line("ready.limit", .waitingToStartLimit, words.duration(w.readyCredentialLimitSeconds)),
                    line("ready.other", .waitingToStartOther, words.duration(w.readyOtherSeconds)),
                ]),
                listGroup("review", .waitingForReviewer, w.review.enumerated().map { index, wait in
                    var item = line(
                        "review.\(index)", wait.rule.map(words.rule) ?? AnalyticsCopy.reviewNoRule.text,
                        words.duration(wait.seconds))
                    item.marker = wait.rule.flatMap { words.removedMarker($0.removed, named: $0.name) }
                    return item
                }),
                group("other", nil, [
                    line("seat", .stepWaitSeat, words.duration(w.seatSeconds)),
                    line("builder", .stepWaitBuilder, words.duration(w.builderSeconds)),
                    line("contract", .stepWaitContract, words.duration(w.contractSeconds)),
                ]),
                listGroup("needsYou", .needsYou, w.needsYou.map { item in
                    line(
                        "needsYou.\(item.kind.rawValue)", AnalyticsCopy.item(item.kind).text,
                        AnalyticsCopy.needsYouLine.filled([
                            "opened": words.count(item.opened), "open": words.count(item.stillOpen),
                            "time": words.duration(item.resolved.medianSeconds),
                        ]))
                }),
                group("questions", .questions, [
                    line("questions.asked", .asked, words.count(q.asked)),
                ] + q.byBasis.map {
                    line("questions.\($0.basis.rawValue)", AnalyticsCopy.basis($0.basis).text, words.count($0.count))
                } + [
                    line("questions.notAnswered", .notAnswered, words.count(q.notAnswered)),
                    line("questions.time", .timeToAnswer, words.duration(q.answered.medianSeconds)),
                ]),
            ])
    }

    func criteria() -> AnalyticsCard {
        let c = figures.criteria
        return AnalyticsCard(
            id: .criteria, title: AnalyticsCopy.criteria.text, counting: AnalyticsCopy.countsSteps.text,
            notRecordedBefore: words.notRecorded(c.notRecordedBefore),
            groups: [
                group("split", nil, [
                    line("onCriterion", .onCriterion, words.duration(c.onCriterionSeconds)),
                    line("unattributed", .unattributed, words.duration(c.unattributedSeconds)),
                    line(
                        "reviewCriterion", .reviewCriterion,
                        words.duration(c.waitReviewSeconds + c.reviewSeconds)),
                ]),
                listGroup("byAgent", .byAgent, c.bySeat.map { build in
                    var item = line(
                        "byAgent.\(build.seat.seatID.contractString)", words.agent(build.seat),
                        AnalyticsCopy.agentBuild.filled([
                            "on": words.duration(build.onCriterionSeconds),
                            "off": words.duration(build.unattributedSeconds),
                        ]))
                    item.marker = words.removedMarker(build.seat.removed, named: build.seat.name)
                    return item
                }),
                listGroup("rework", .reworkHeading, c.reworkByRound.map {
                    line(
                        "rework.\($0.round)", AnalyticsCopy.reworkTry.filled(["count": words.count($0.round)]),
                        words.duration($0.seconds))
                }),
                listGroup("top", .topCriteria, c.topCriteria.map { top in
                    var item = AnalyticsLine(
                        id: "top.\(top.criterionID.contractString)",
                        label: top.task.contentDeleted ? AnalyticsCopy.contentDeleted.text
                            : top.text ?? AnalyticsCopy.contentDeleted.text,
                        value: words.duration(top.seconds), action: .task(top.task.taskID))
                    item.detail = words.task(top.task)
                    return item
                }),
            ])
    }

    func reviews() -> AnalyticsCard {
        let r = figures.reviews
        let first = r.doneAtFirstReview
        return AnalyticsCard(
            id: .reviews, title: AnalyticsCopy.reviews.text, counting: AnalyticsCopy.countsEvents.text,
            notRecordedBefore: words.notRecorded(r.notRecordedBefore),
            groups: [
                group("verdicts", nil, [
                    count("passed", .passed, r.passed),
                    count("failed", .failed, r.failed, drill: .failedReviews),
                    count("failedOnCriteria", .failedOnCriteria, r.failedUnderCriteria, drill: .failedReviews, "criteria"),
                ]),
                listGroup("failedByRule", .failedByRule, r.failedByRule.map { rule in
                    var item = line(
                        "failedByRule.\(rule.rule.ruleID.contractString)", words.rule(rule.rule), words.count(rule.count),
                        drill: rule.count > 0 ? .failedReviews : nil, rule.rule.ruleID.contractString)
                    item.marker = words.removedMarker(rule.rule.removed, named: rule.rule.name)
                    return item
                }),
                listGroup("byReviewer", .byReviewer, r.byReviewer.map { reviewer in
                    var item = line(
                        "byReviewer.\(reviewer.seat.seatID.contractString)", words.agent(reviewer.seat),
                        AnalyticsCopy.reviewerLine.filled([
                            "passed": words.count(reviewer.passed), "failed": words.count(reviewer.failed),
                        ]))
                    item.marker = words.removedMarker(reviewer.seat.removed, named: reviewer.seat.name)
                    return item
                }),
                listGroup("failedByBuilder", .failedByBuilder, r.failedByBuilder.map { builder in
                    var item = line(
                        "failedByBuilder.\(builder.seat.seatID.contractString)", words.agent(builder.seat),
                        words.count(builder.count))
                    item.marker = words.removedMarker(builder.seat.removed, named: builder.seat.name)
                    return item
                }),
                listGroup("tries", .triesToDone, r.doneRounds.map {
                    line(
                        "tries.\($0.round)", AnalyticsCopy.doneOnTry.filled(["count": words.count($0.round)]),
                        words.count($0.tasks), drill: $0.tasks > 0 ? .doneInRounds : nil, String($0.round))
                }),
                group("other", nil, [
                    line(
                        "firstReview", .doneAtFirstReview,
                        first.of > 0 ? AnalyticsCopy.shareOf.filled([
                            "share": words.share(first.share), "count": words.count(first.tasks),
                            "total": words.count(first.of),
                        ]) : words.share(first.share),
                        drill: first.tasks > 0 ? .doneAtFirstReview : nil),
                    count("reassigned", .movedToStrongerModel, r.reassigned, drill: .reassigned),
                    count("roundsExceeded", .sentBackTooOften, r.roundsExceeded, drill: .roundsExceeded),
                    count("reviewReleased", .reviewsLetGo, r.reviewReleased, drill: .reviewReleased),
                    count("reviewLeaseExpired", .reviewsTakenBackQuiet, r.reviewLeaseExpired, drill: .reviewLeaseExpired),
                ]),
            ])
    }

    func ruleChecks() -> AnalyticsCard {
        let checks = figures.ruleChecks
        let groups = checks.rules.map { row in
            let id = row.rule.ruleID.contractString
            return AnalyticsGroup(
                id: "rule.\(id)", title: words.rule(row.rule),
                marker: words.removedMarker(row.rule.removed, named: row.rule.name),
                lines: [
                    line("rule.\(id).tries", .tries, words.count(row.attempts)),
                    line("rule.\(id).wait", .averageWait, words.duration(row.averageQueueSeconds)),
                    line("rule.\(id).run", .averageRun, words.duration(row.averageRunSeconds)),
                    line("rule.\(id).kept", .keptTasksWaiting, words.duration(row.heldUpSeconds)),
                    line("rule.\(id).spend", .summarySpend, words.spend(row.spend, tokens: row.tokens)),
                ] + row.results.map {
                    line("rule.\(id).\($0.result.rawValue)", AnalyticsCopy.result($0.result).text, words.count($0.count))
                } + [
                    line("rule.\(id).letThrough", .letThrough, words.count(row.overrides)),
                ])
        }
        return AnalyticsCard(
            id: .ruleChecks, title: AnalyticsCopy.ruleChecks.text, counting: AnalyticsCopy.countsChecks.text,
            notRecordedBefore: words.notRecorded(checks.notRecordedBefore),
            groups: groups.isEmpty ? [group("none", nil, [line("none", AnalyticsCopy.noRuleChecks.text, "")])] : groups)
    }

    func interruptions() -> AnalyticsCard {
        let i = figures.interruptions
        let r = i.recovery
        var recovery = [
            line("recovery.handoff", .recoveredByHandoff, words.count(r.byHandoff)),
            line("recovery.agent", .recoveredByAgent, words.count(r.byAgent)),
            line("recovery.taskEnding", .recoveredByTaskEnding, words.count(r.byTaskEnding)),
            line("recovery.stillOpen", .recoveryStillWaiting, words.count(r.stillOpen)),
            line("recovery.time", .recoveryTime, words.durations(r.durations)),
            line("recovery.longest", .longest, words.duration(r.longestSeconds)),
        ]
        if let ceiling = r.ceilingSeconds {
            recovery.append(line(
                "recovery.ceiling", AnalyticsCopy.aboveTarget.filled(["time": words.duration(Double(ceiling))]),
                r.aboveCeiling.map(words.count) ?? words.dash))
        } else {
            recovery.append(line("recovery.ceiling", .noCeiling, ""))
        }
        return AnalyticsCard(
            id: .interruptions, title: AnalyticsCopy.interruptions.text, counting: AnalyticsCopy.countsRecovery.text,
            notRecordedBefore: words.notRecorded(i.notRecordedBefore),
            groups: [
                group("total", nil, [line("total", .interruptions, words.count(i.total))]),
                listGroup("byAccount", .byAccount, i.byCredential.enumerated().map { index, row in
                    line(
                        "byAccount.\(index)", words.credential(row.credential),
                        AnalyticsCopy.accountLine.filled([
                            "limits": words.count(row.limits), "signOuts": words.count(row.signOuts),
                        ]))
                }),
                listGroup("byLimit", .byLimit, i.byWindow.map {
                    line("byLimit.\($0.window.rawValue)", AnalyticsCopy.window($0.window).text, words.count($0.count))
                }),
                listGroup("jobs", .jobInterruptions, i.jobs.enumerated().map { index, job in
                    line(
                        "jobs.\(index)",
                        AnalyticsCopy.jobLine.filled([
                            "work": AnalyticsCopy.job(job.jobKind).text, "account": words.credential(job.credential),
                        ]),
                        words.count(job.count))
                }),
                group("recovery", .recovery, recovery),
                group("waited", .waitedForAccount, [
                    line("waited.limit", .stepWaitLimit, words.duration(i.waitLimitSeconds)),
                    line("waited.ready", .waitingToStartLimit, words.duration(i.waitReadyCredentialLimitSeconds)),
                ]),
                listGroup("handoffs", .handoffs, i.handoffs.enumerated().map { index, handoff in
                    line(
                        "handoffs.\(index)",
                        AnalyticsCopy.handoffLine.filled([
                            "from": words.credential(handoff.from), "to": words.credential(handoff.to),
                        ]),
                        words.count(handoff.count))
                }),
                group("restarts", .restarts, [
                    line("restarts.queued", .restarted, words.count(i.restarts.queued)),
                    line("restarts.exhausted", .stoppedRepeatedly, words.count(i.restarts.exhausted)),
                    line("restarts.reset", .restartsReset, words.count(i.restarts.reset)),
                ]),
            ])
    }

    func spend() -> AnalyticsCard {
        let s = figures.spend
        let byTokens = s.buckets.allSatisfy { $0.spend == 0 } && s.buckets.contains { $0.tokens > 0 }
        let bars = s.buckets.map { bucket in
            let date = words.bucket(bucket.start)
            return AnalyticsBar(
                id: bucket.start, label: date,
                value: byTokens ? Double(bucket.tokens) : NSDecimalNumber(decimal: bucket.spend).doubleValue,
                lines: [],
                spoken: AnalyticsCopy.chartSpendBar.filled([
                    "date": date, "amount": words.dollars(bucket.spend), "count": words.count(bucket.tokens),
                ]))
        }
        let title = byTokens
            ? chartTitle(day: .chartTokensByDay, week: .chartTokensByWeek)
            : chartTitle(day: .chartSpendByDay, week: .chartSpendByWeek)
        return AnalyticsCard(
            id: .spend, title: AnalyticsCopy.spend.text, counting: AnalyticsCopy.countsEvents.text,
            notRecordedBefore: words.notRecorded(s.notRecordedBefore),
            notes: [AnalyticsCopy.loginNote.text],
            chart: AnalyticsChart(title: title, bars: bars),
            groups: [
                group("total", nil, [
                    line(
                        "total", .total, words.spend(s.spend, tokens: s.tokens),
                        drill: s.tokens > 0 || s.spend > 0 ? .spend : nil),
                ]),
                listGroup("byProject", .byProject, s.byProject.map {
                    line(
                        "byProject.\($0.project.projectID?.contractString ?? "none")", words.project($0.project),
                        words.spend($0.spend, tokens: $0.tokens))
                }),
                listGroup("topTasks", .topTasks, s.topTasks.map {
                    AnalyticsLine(
                        id: "topTasks.\($0.task.taskID.contractString)", label: words.task($0.task),
                        value: words.spend($0.spend, tokens: $0.tokens), action: .task($0.task.taskID))
                }),
                listGroup("byWork", .byWork, s.byWork.map {
                    line("byWork.\($0.work.rawValue)", AnalyticsCopy.work($0.work).text, words.spend($0.spend, tokens: $0.tokens))
                }),
                listGroup("byCredential", .byCredential, s.byCredential.enumerated().map { index, row in
                    line("byCredential.\(index)", words.credential(row.credential), words.spend(row.spend, tokens: row.tokens))
                }),
                AnalyticsGroup(
                    id: "allTime", title: AnalyticsCopy.budgets.text, note: AnalyticsCopy.countsAllTime.text,
                    lines: s.budgets.map { budget in
                        line(
                            "budget.\(budget.project.projectID?.contractString ?? "none")", words.project(budget.project),
                            budget.budget.map {
                                AnalyticsCopy.budgetLine.filled(["amount": words.dollars(budget.spent), "budget": words.dollars($0)])
                            } ?? AnalyticsCopy.noBudget.filled(["amount": words.dollars(budget.spent)]))
                    } + [count("overCap", .overCap, s.overCap, drill: .overCap)]),
            ])
    }

    func agents() -> AnalyticsCard {
        let groups = figures.agents.seats.map { agent in
            let id = agent.seat.seatID.contractString
            return AnalyticsGroup(
                id: "agent.\(id)", title: words.agent(agent.seat),
                marker: words.removedMarker(agent.seat.removed, named: agent.seat.name),
                lines: [
                    line("agent.\(id).working", .workingTime, words.duration(agent.workingSeconds)),
                    line("agent.\(id).builtDone", .builtDone, words.count(agent.builtDone)),
                    line("agent.\(id).reviews", .reviewsEnded, words.count(agent.reviewsEnded)),
                    line("agent.\(id).firstReview", .firstReviewShare, words.share(agent.firstReviewShare)),
                    line("agent.\(id).onCriterion", .onCriterionShare, words.share(agent.onCriterionShare)),
                    line("agent.\(id).spend", .summarySpend, words.spend(agent.spend, tokens: agent.tokens)),
                    line("agent.\(id).interruptions", .agentInterruptions, words.count(agent.interruptions)),
                    line("agent.\(id).restarts", .agentRestarts, words.count(agent.restarts)),
                ])
        }
        return AnalyticsCard(
            id: .agents, title: AnalyticsCopy.agents.text, counting: AnalyticsCopy.countsSteps.text,
            groups: groups.isEmpty ? [group("none", nil, [line("none", AnalyticsCopy.noneInPeriod.text, "")])] : groups)
    }

    func outwardActions() -> AnalyticsCard {
        let a = figures.outwardActions
        return AnalyticsCard(
            id: .outwardActions, title: AnalyticsCopy.outwardActions.text, counting: AnalyticsCopy.countsEvents.text,
            notRecordedBefore: words.notRecorded(a.notRecordedBefore),
            groups: [
                group("counts", nil, [
                    line("requested", .requested, words.count(a.requested)),
                    line("approvedByYou", .approvedByYou, words.count(a.approvedByOwner)),
                    line("approvedByOrchestrator", .approvedByOrchestrator, words.count(a.approvedByOrchestrator)),
                    line("reportedDone", .reportedDone, words.count(a.reportedDone)),
                    line("markedDone", .markedDone, words.count(a.markedDone)),
                    line("waived", .waived, words.count(a.waived)),
                    line("stopped", .stopped, words.count(a.stopped)),
                    line("withdrawn", .withdrawn, words.count(a.withdrawn)),
                    line("revoked", .approvalTakenBack, words.count(a.revoked)),
                    line("toApproval", .timeToApproval, words.duration(a.toApproval.medianSeconds)),
                    line("approvalsOverturned", .approvalsOverturned, words.count(a.approvalsOverturned)),
                    line("answersOverturned", .answersOverturned, words.count(a.answersOverturned)),
                ]),
            ])
    }

    func workInProgress() -> AnalyticsCard {
        let w = figures.workInProgress
        return AnalyticsCard(
            id: .workInProgress, title: AnalyticsCopy.workInProgress.text, counting: AnalyticsCopy.countsNow.text,
            groups: [
                group("total", nil, [count("total", .openTasks, w.tasks, drill: .workInProgress)]),
                listGroup("byKind", .whereNow, w.byKind.map {
                    line(
                        "byKind.\($0.stepKind.rawValue)", AnalyticsCopy.step($0.stepKind).text, words.count($0.tasks),
                        drill: $0.tasks > 0 ? .workInProgress : nil, $0.stepKind.rawValue)
                }),
                listGroup("open", .openLongest, w.openSteps.map { step in
                    AnalyticsLine(
                        id: "open.\(step.task.taskID.contractString)", label: words.task(step.task),
                        value: AnalyticsCopy.openFor.filled([
                            "step": AnalyticsCopy.step(step.stepKind).text, "time": words.duration(step.seconds),
                        ]),
                        action: .task(step.task.taskID))
                }),
            ])
    }
}
