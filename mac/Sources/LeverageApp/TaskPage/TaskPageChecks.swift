import Foundation
import LeverageKit

/// One line of the Timing section: a step, its plain name and how long it took.
struct TimingRow: Identifiable, Equatable, Sendable {
    let id: Int
    let kind: StepKind
    let name: String
    let seconds: Double
    let durationText: String
    /// The step is still open: its time is counted to the page's reading.
    let isOpen: Bool
}

/// The Timing section: the steps in order, the time before the task left
/// Ideas listed apart, and the total, which is the task's lifetime (RD-28).
struct TimingContent: Equatable, Sendable {
    let rows: [TimingRow]
    /// The sum of the Time in Ideas, open while a step in it is.
    let beforeIdeas: TimingRow?
    /// The steps, or their parts, inside the Time in Ideas, in order, with
    /// their names and open state: a hold while the task is in Ideas stays
    /// in view. They add up to `beforeIdeas` and are outside the total.
    let ideaRows: [TimingRow]
    let totalSeconds: Double
    let totalText: String
}

/// One line of the checklist: a check, in the owner's words (RD-28).
struct CheckRowContent: Identifiable, Equatable, Sendable {
    let id: UUID
    let ruleName: String
    let momentText: String
    let resultText: String
    /// Text a model wrote about the task: shown as it was written.
    let reason: String?
    let timeText: String?
    let wordingText: String
    let checkerText: String
    let onFailText: String?
    /// "You let it through", with the owner's reason, once it was let through.
    let overrideText: String?
    let isGreyed: Bool
    let canLetThrough: Bool
    let canRunAgain: Bool
}

extension TaskPageModel {
    /// The Timing section, or nil when the read carries no steps. The time before
    /// the task left Ideas is listed apart, outside the total: the total runs
    /// from the move to Backlog, as the reports measure a task (PRD rule 7,
    /// L282, L321), so the rows alone add up to it (review finding 23).
    ///
    /// Where Time in Ideas ends is the server's: each step's `ideasSeconds` is
    /// its part before the task's effective promotion, split as the analytics
    /// read splits it, so a hold that spans the promotion is cut at it and an
    /// idea never promoted is all Time in Ideas. A server that sends no split
    /// leaves idea steps as the time in Ideas. Each step keeps its row: its
    /// part in Ideas is listed under Before it left Ideas, the rest above the
    /// total, so a step that spans the promotion has a row in each. The page
    /// only adds the parts up, in whole microseconds (see `apportioned`).
    var timing: TimingContent? {
        guard let page, !page.steps.isEmpty else { return nil }
        var rows: [Part] = []
        var ideaRows: [Part] = []
        for (index, step) in page.steps.enumerated() {
            let whole = Self.micros(step.seconds)
            let fallback = step.kind == .idea ? step.seconds : 0
            let ideas = min(max(Self.micros(step.ideasSeconds ?? fallback), 0), whole)
            let open = step.closedAt == nil
            let inIdeas = ideas > 0 || step.kind == .idea
            // The part in Ideas is open only while no part of the step is after it.
            if inIdeas { ideaRows.append(Part(index: index, kind: step.kind, micros: ideas, open: open && ideas == whole)) }
            if !inIdeas || ideas < whole { rows.append(Part(index: index, kind: step.kind, micros: whole - ideas, open: open)) }
        }
        let total = rows.reduce(Int64(0)) { $0 + $1.micros }
        let ideaTotal = ideaRows.reduce(Int64(0)) { $0 + $1.micros }
        let beforeIdeas = ideaRows.first.map { first in
            TimingRow(
                id: first.index, kind: .idea, name: TaskPageCopy.stepName(.idea).text, seconds: Self.seconds(ideaTotal),
                durationText: Self.words(ideaTotal), isOpen: ideaRows.contains(where: \.open))
        }
        return TimingContent(
            rows: Self.timingRows(rows), beforeIdeas: beforeIdeas, ideaRows: Self.timingRows(ideaRows),
            totalSeconds: Self.seconds(total), totalText: Self.words(total))
    }

    /// One row's worth of a step: its whole microseconds in one group.
    struct Part {
        let index: Int
        let kind: StepKind
        let micros: Int64
        let open: Bool
    }

    private static func timingRows(_ parts: [Part]) -> [TimingRow] {
        zip(parts, apportioned(parts)).map { part, shown in
            TimingRow(
                id: part.index, kind: part.kind, name: TaskPageCopy.stepName(part.kind).text,
                seconds: seconds(part.micros), durationText: DurationWords.text(seconds: shown, showingSeconds: true),
                isOpen: part.open)
        }
    }

    /// The whole seconds each part shows, so that what the owner reads adds
    /// up (Release acceptance: steps sum to the lifetime within one second;
    /// FR-169: a task's time by kind agrees with Analytics). Guarantees:
    ///
    /// - the parts sum exactly to the group's total, its microseconds rounded
    ///   half up to the second, which is the total the page shows;
    /// - the parts of one step kind sum to that kind's time rounded down or
    ///   up, so within one second of it: the total's whole seconds are shared
    ///   among the kinds by largest remainder, ties to the kind seen first;
    /// - within a kind, a part shows the difference between the kind's
    ///   elapsed time rounded at its end and at the end of the kind's part
    ///   before, so a closed part keeps its time while the open, last part
    ///   grows. The one exception: when the sharing among kinds changes, the
    ///   last part of a kind that was rounded the other way moves by one
    ///   second.
    static func apportioned(_ parts: [Part]) -> [Int] {
        let unit: Int64 = 1_000_000
        var kinds: [StepKind] = []
        var kindMicros: [StepKind: Int64] = [:]
        for part in parts {
            if kindMicros[part.kind] == nil { kinds.append(part.kind) }
            kindMicros[part.kind, default: 0] += part.micros
        }
        var target = kindMicros.mapValues { Int($0 / unit) }
        let total = wholeSeconds(parts.reduce(Int64(0)) { $0 + $1.micros })
        let ranked = kinds.enumerated().sorted { lhs, rhs in
            let (left, right) = (kindMicros[lhs.element]! % unit, kindMicros[rhs.element]! % unit)
            return left != right ? left > right : lhs.offset < rhs.offset
        }
        for (_, kind) in ranked.prefix(max(total - target.values.reduce(0, +), 0)) { target[kind]! += 1 }

        var shown = [Int](repeating: 0, count: parts.count)
        var elapsed: [StepKind: Int64] = [:]
        var reached: [StepKind: Int] = [:]
        for (offset, part) in parts.enumerated() {
            elapsed[part.kind, default: 0] += part.micros
            let boundary = wholeSeconds(elapsed[part.kind]!)
            shown[offset] = boundary - reached[part.kind, default: 0]
            reached[part.kind] = boundary
        }
        for kind in kinds {
            var difference = target[kind]! - reached[kind]!
            for offset in parts.indices.reversed() where parts[offset].kind == kind && difference != 0 {
                let change = max(difference, -shown[offset])
                shown[offset] += change
                difference -= change
            }
        }
        return shown
    }

    /// A step's seconds as whole microseconds, the server's own precision.
    private static func micros(_ seconds: Double) -> Int64 { Int64((seconds * 1_000_000).rounded()) }

    private static func seconds(_ value: Double) -> String { DurationWords.text(seconds: Int(value.rounded())) }

    private static func seconds(_ micros: Int64) -> Double { Double(micros) / 1_000_000 }

    /// Microseconds to the nearest whole second, a half second up.
    private static func wholeSeconds(_ micros: Int64) -> Int { Int((max(micros, 0) + 500_000) / 1_000_000) }

    private static func words(_ micros: Int64) -> String {
        DurationWords.text(seconds: wholeSeconds(micros), showingSeconds: true)
    }

    /// The checklist, one line for each check in order of creation, those that
    /// did not apply and the policies greyed (RD-28, RD-49).
    var checks: [CheckRowContent] {
        guard let page else { return [] }
        return page.ruleChecks.map { row in
            let overridden = row.overriddenAt != nil
            let time = Self.timeText(row)
            let onFail: String? = switch row.onFail {
            case .block: TaskPageCopy.onFailBlock.text
            case .warn: TaskPageCopy.onFailWarn.text
            case nil: nil
            }
            var overrideText: String?
            if overridden {
                let why = row.overrideReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                overrideText = why.isEmpty
                    ? TaskPageCopy.youLetItThrough.text : TaskPageCopy.youLetItThroughWhy.filled(["reason": why])
            }
            return CheckRowContent(
                id: row.id, ruleName: row.ruleName, momentText: row.momentName, resultText: Self.resultText(row),
                reason: row.reason, timeText: time,
                wordingText: TaskPageCopy.wordingOf.filled([
                    "number": String(row.version), "date": Self.dateText(row.versionSavedAt, clock: clock),
                ]),
                checkerText: (row.checker == .app ? TaskPageCopy.checkerApp : .checkerModel).text,
                onFailText: onFail, overrideText: overrideText,
                isGreyed: row.result == .notApplicable || row.result == .withdrawn || row.onFail == nil,
                canLetThrough: row.canOverride && !overridden, canRunAgain: row.canRerun && !overridden)
        }
    }

    /// A check's wait (queue time) and run as two figures. A check tried more than once shows each
    /// try's own figures, as the read gives them, so a retry does not hide the first try's times.
    private static func timeText(_ row: RuleCheckRow) -> String? {
        func join(_ queue: Double?, _ run: Double?) -> String? {
            let parts = [
                queue.map { TaskPageCopy.checkWaited.filled(["time": seconds($0)]) },
                run.map { TaskPageCopy.checkRan.filled(["time": seconds($0)]) },
            ].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
        guard row.attempts.count > 1 else { return join(row.queueSeconds, row.runSeconds) }
        let tries = row.attempts.sorted { $0.attemptNumber < $1.attemptNumber }.compactMap { attempt -> String? in
            let queue = attempt.startedAt.map { $0.timeIntervalSince(attempt.queuedAt) }
            let run = attempt.startedAt.flatMap { start in attempt.finishedAt.map { $0.timeIntervalSince(start) } }
            return join(queue, run).map {
                TaskPageCopy.checkAttempt.filled(["number": String(attempt.attemptNumber), "times": $0])
            }
        }
        return tries.isEmpty ? join(row.queueSeconds, row.runSeconds) : tries.joined(separator: "; ")
    }

    private static func resultText(_ row: RuleCheckRow) -> String {
        switch row.result {
        case .passed: TaskPageCopy.checkPassed.text
        case .failed: TaskPageCopy.checkFailed.text
        case .notApplicable: TaskPageCopy.checkNotApplicable.text
        case .applied: TaskPageCopy.checkApplied.text
        case .error: TaskPageCopy.checkError.text
        case .withdrawn: TaskPageCopy.checkWithdrawn.text
        // A check with no result is running, or is the one held at the re-run limit, which waits for the owner.
        case nil: (row.canOverride ? TaskPageCopy.checkTooManyTimes : TaskPageCopy.checkBeingChecked).text
        }
    }

    /// The day a rule's wording was saved: the Mac's short date, in the card's calendar.
    private static func dateText(_ date: Date, clock: ResetClock) -> String {
        let calendar = clock.calendar
        return date.formatted(
            Date.FormatStyle(
                date: .abbreviated, time: .omitted, locale: clock.locale, calendar: calendar,
                timeZone: calendar.timeZone))
    }

    /// What the page says while a command waits for its checks, naming the
    /// rules it waits on when the page lists them (RD-29).
    var pendingLine: String? {
        guard let page, let pending = page.pending else { return nil }
        var names: [String] = []
        for id in pending.waitingOnRuleIDs {
            guard let name = page.ruleChecks.first(where: { $0.ruleID == id })?.ruleName, !names.contains(name) else {
                continue
            }
            names.append(name)
        }
        if names.isEmpty { return TaskPageCopy.beingChecked.text }
        return TaskPageCopy.beingCheckedBy.filled(["rules": names.joined(separator: ", ")])
    }

    /// The reason of the last failed check that keeps a task's contract
    /// incomplete, while that hold is open and the owner has not let it through.
    var contractCheckReason: String? {
        guard let page, openHolds.contains(where: { $0.reason == .contractIncomplete }) else { return nil }
        let reason = page.ruleChecks.last {
            $0.hook == .taskBeforeReady && $0.result == .failed && $0.overriddenAt == nil
                && !($0.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }?.reason
        return reason
    }

    var draftState: DraftState { page?.draft ?? .none }

    /// What the page says of a contract draft that is under way or was not written.
    var draftLine: String? {
        switch draftState {
        case .none: nil
        case .queued: TaskPageCopy.draftQueued.text
        case .writing: TaskPageCopy.draftWriting.text
        case .notWritten: TaskPageCopy.draftNotWritten.text
        }
    }

    /// Draft the details: a Backlog task with no draft under way and no check running.
    var canDraftDetails: Bool {
        guard let page, page.task.state == .backlog, page.pending == nil, !isBusy else { return false }
        return draftState == .none || draftState == .notWritten
    }
}
