import Foundation
import LeverageKit
import Observation

@MainActor
@Observable
final class AgentFloorModel {
    private(set) var floor: AgentFloor?
    private(set) var state: RosterModel.State = .loading

    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let calendar: () -> Calendar

    init(api: any OwnerAPI, now: @escaping () -> Date = Date.init,
         calendar: @escaping () -> Calendar = { .autoupdatingCurrent }) {
        self.api = api
        self.now = now
        self.calendar = calendar
    }

    private static let workingStates: Set<FloorState> = [
        .working, .startingATask, .reviewing, .doingAJob, .replyingInChat,
    ]

    var summary: String? {
        guard let floor else { return nil }
        let counts = floor.counts.filter { $0.count > 0 }.map {
            AgentsCopy.stateCount.filled([
                "count": String($0.count), "state": AgentsCopy.state($0.state).text.lowercased(),
            ])
        }
        let spend = AgentsCopy.reportedSpendToday.filled(["amount": AgentsCopy.dollars(floor.reportedSpend)])
        let done = AgentsCopy.doneToday.filled(["count": String(floor.done)])
        return (counts + [spend, done]).joined(separator: " · ")
    }

    /// Option A concise header summary: "{n} agent(s)" + "{n} working" + "{n} needs you".
    var teamSummary: String? {
        guard let floor else { return nil }
        var parts = [AgentsCopy.summaryAgentCount(floor.cards.count)]
        let working = floor.cards.filter { Self.workingStates.contains($0.state) }.count
        if working > 0 { parts.append(AgentsCopy.summaryWorkingCount(working)) }
        let waiting = floor.cards.filter { $0.state == .waitingOnYou }.count
        if waiting > 0 { parts.append(AgentsCopy.summaryNeedsYouCount(waiting)) }
        return parts.joined(separator: " · ")
    }

    /// One read covers both committed changes and time boundaries (FR-124).
    /// Recompute the start of the day at each read, including after a time-zone change.
    func keepCurrent(every interval: Duration = .seconds(2)) async {
        while !Task.isCancelled {
            await load()
            guard state != .signedOut else { return }
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }

    func load() async {
        do {
            let answer = try await api.agentFloor(since: calendar().startOfDay(for: now()))
            guard !Task.isCancelled else { return }
            if floor != answer { floor = answer }
            state = .loaded
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch let error as TransportError where error.code == .unauthenticated {
            if !Task.isCancelled { state = .signedOut }
        } catch {
            if !Task.isCancelled { state = .failed(ShellCopy.sentence(for: error)) }
        }
    }
}

/// The lines and progress indicator on a card, all timed from the same server read.
struct AgentFloorCardPresentation {
    let card: FloorCard
    let asOf: Date

    var rosterRow: RosterRow {
        RosterRow(seat: card.seat, loginName: nil, doing: nil, now: asOf)
    }

    var providerGroup: ProviderGroup { card.seat.provider.group }

    var isCalmIdle: Bool { card.state == .idle || card.state == .paused }

    var isExternalPrompt: Bool { card.seat.credentialID == nil }

    var hasDetails: Bool { true }

    var statusLabel: String {
        switch card.state {
        case .waitingOnYou: AgentsCopy.floorNeedsYou.text
        case .waitingForAnAccount: AgentsCopy.floorAccountWait.text
        default: AgentsCopy.state(card.state).text
        }
    }

    var statusTone: Tokens.Tone? {
        switch card.state {
        case .waitingOnYou, .waitingForAnAccount: .wait
        case .stopped, .notConnected: .stop
        case .working, .startingATask, .reviewing, .doingAJob, .replyingInChat: .info
        case .paused, .notConnectedYet, .idle: nil
        }
    }

    var workTask: FloorTask? {
        switch card.work {
        case .task(let task, _, _, _, _, _), .provisional(let task, _), .review(let task, _): task
        case .job(_, let task, _): task
        case nil: nil
        }
    }

    var workLine: String? {
        switch card.work {
        case .task(_, let began, _, _, _, _):
            timed(.workElapsed, since: began)
        case .review(_, let began):
            timed(.reviewElapsed, since: began)
        case .provisional:
            AgentsCopy.checksRunning.text
        case .job(let kind, _, _):
            AgentsCopy.job(kind).text
        case nil: nil
        }
    }

    var projectLine: String? {
        guard case .task(let task, _, _, _, _, _) = card.work else { return nil }
        return task.projectName ?? AddTaskCopy.noProject.text
    }

    var criterion: String? {
        guard case .task(_, _, let criterion, _, _, _) = card.work else { return nil }
        return criterion
    }

    var progressLine: String? {
        guard case .task(_, _, _, let passed, let total, _) = card.work else { return nil }
        return AgentsCopy.criteriaPassed.filled(["passed": String(passed), "total": String(total)])
    }

    var progress: Double? {
        guard case .task(_, _, _, let passed, let total, _) = card.work, total > 0 else { return nil }
        return Double(passed) / Double(total)
    }

    var spendLine: String? {
        guard case .task(_, _, _, _, _, let spent) = card.work else { return nil }
        return AgentsCopy.reportedSpend.filled(["amount": AgentsCopy.dollars(spent)])
    }

    func actionLabel(_ action: AgentsCopy) -> String {
        AgentsCopy.agentAction.filled(["action": action.text, "agent": card.seat.name])
    }

    var showsNextTask: Bool {
        guard card.state == .idle || card.state == .replyingInChat else { return false }
        return card.work == nil && card.seat.permissions.work && card.seat.permissions.deliver &&
            (card.seat.role == .builder || card.seat.role == .general)
    }

    var replyLine: String? {
        guard card.openMentionAttemptID != nil, let started = card.replyStartedAt else { return nil }
        return ChatCopy.replyInProgress.filled([
            "time": DurationWords.text(seconds: max(0, Int(asOf.timeIntervalSince(started))))
        ])
    }

    var waitLine: String? {
        guard card.state == .waitingOnYou, let since = card.since else { return nil }
        return timed(.waitElapsed, since: since)
    }

    var waitReasonLine: String {
        if let reason = card.waitReason.flatMap(HoldReason.init(rawValue:)) {
            if let copy = BoardCopy.note(for: reason) ?? BoardCopy.chip(for: reason) { return copy.text }
        }
        return AgentsCopy.waitNeedsYou.text
    }

    var accountLine: String? {
        guard card.state == .waitingForAnAccount else { return nil }
        let account = card.credentialName ?? AgentsCopy.anAccount.text
        guard let reset = card.resetAt else {
            return AgentsCopy.accountResetUnknown.filled(["account": account])
        }
        let referenceTime = asOf
        let clock = ResetClock(now: { referenceTime }, calendar: .autoupdatingCurrent, locale: .current)
        return AgentsCopy.accountReset.filled(["account": account, "time": ResetTime.text(for: reset, clock: clock)])
    }

    var moreItemsLine: String? {
        switch card.moreItems {
        case 0: nil
        case 1: AgentsCopy.moreItem.text
        default: AgentsCopy.moreItems.filled(["count": String(card.moreItems)])
        }
    }

    var oldestItemHeading: String? {
        guard let item = card.oldestItem else { return nil }
        var names = NeedsYouNames(seats: [card.id: card.seat])
        if let task = workTask { names.tasks[task.id] = task.title }
        return NeedsYouWords.heading(for: item, names: names)
    }

    private func timed(_ copy: AgentsCopy, since: Date) -> String {
        copy.filled(["time": DurationWords.text(seconds: Int(asOf.timeIntervalSince(since)))])
    }
}
