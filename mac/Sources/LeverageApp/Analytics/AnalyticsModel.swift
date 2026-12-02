import Foundation
import LeverageKit
import Observation

/// The Analytics section of the Rules tab (FR-155 to FR-169). It reads the
/// figures when it opens, when the period or the project changes, and on
/// Refresh, and never otherwise: the figures are not updated live. Every
/// read sends the Mac's time zone by its IANA name. Reading writes nothing.
@MainActor
@Observable
final class AnalyticsModel {
    enum State: Equatable, Sendable {
        case loading
        case loaded
        case failed(ShellCopy)
        /// The sign-in ended. The shell returns the app to Sign in.
        case signedOut
    }

    /// The tasks behind one figure, shown over the section (FR-169).
    struct TaskList: Equatable, Sendable {
        enum State: Equatable, Sendable {
            case loading
            case loaded
            case failed(ShellCopy)
        }

        struct Row: Identifiable, Equatable, Sendable {
            let id: UUID
            let title: String
            let state: String
            let measure: String?
        }

        let drill: AnalyticsDrill
        var state: State = .loading
        var total: String?
        var rows: [Row] = []
    }

    static let periods: [AnalyticsPeriod] = [.today, .last7Days, .last30Days, .last90Days, .allTime]

    private(set) var state: State = .loading
    private(set) var period: AnalyticsPeriod = .last7Days
    private(set) var project: AnalyticsProjectFilter = .all
    private(set) var figures: AnalyticsFigures?
    /// "Read at 14:02": the database time the figures were read at.
    private(set) var readAt: String?
    private(set) var list: TaskList?
    private(set) var isReading = false

    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private let words: AnalyticsWords
    @ObservationIgnored private let openTask: @MainActor (UUID) -> Void
    @ObservationIgnored private var generation = 0
    /// What the figures on screen were read with: a drill-down reads the
    /// tasks behind them under the same period, project and time zone, even
    /// after the pickers changed and that read failed or is still running.
    @ObservationIgnored private var figuresRead: (period: AnalyticsPeriod, project: AnalyticsProjectFilter, timeZone: String)?
    @ObservationIgnored private var listGeneration = 0

    init(
        api: any OwnerAPI, timeZone: TimeZone = .current, locale: Locale = .current,
        openTask: @escaping @MainActor (UUID) -> Void = { _ in }
    ) {
        self.api = api
        self.words = AnalyticsWords(timeZone: timeZone, locale: locale)
        self.openTask = openTask
    }

    /// The Mac's time zone, by the IANA name every read sends (FR-155).
    var timeZone: String { Self.ianaName(of: words.timeZone) }

    /// The zone's IANA name, as the server accepts it. A zone made from an
    /// offset alone ("GMT+0100") is not one: it becomes UTC at no offset,
    /// Etc/GMT-1 and the like at a whole hour (the sign is POSIX's, the
    /// reverse), else the first known zone at the same offset now, else UTC.
    static func ianaName(of zone: TimeZone, known: Set<String> = Set(TimeZone.knownTimeZoneIdentifiers)) -> String {
        if known.contains(zone.identifier) { return zone.identifier }
        let offset = zone.secondsFromGMT()
        if offset == 0 { return "UTC" }
        let hours = offset / 3600
        if offset % 3600 == 0, (-12...14).contains(hours) {
            return "Etc/GMT\(hours > 0 ? "-" : "+")\(abs(hours))"
        }
        return known.sorted().first { TimeZone(identifier: $0)?.secondsFromGMT() == offset } ?? "UTC"
    }

    func load() async {
        generation += 1
        let mine = generation
        isReading = true
        defer { if mine == generation { isReading = false } }
        if figures == nil, state != .signedOut { state = .loading }
        let asked = (period: period, project: project, timeZone: timeZone)
        do {
            let answer = try await api.analytics(period: asked.period, timeZone: asked.timeZone, project: asked.project)
            guard mine == generation, !Task.isCancelled else { return }
            figures = AnalyticsFigures(answer, words: words)
            figuresRead = asked
            readAt = AnalyticsCopy.readAt.filled(["time": words.clock(answer.meta.asOf)])
            state = .loaded
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch let error as TransportError where error.code == .unauthenticated {
            if mine == generation { state = .signedOut }
        } catch {
            if mine == generation { state = .failed(ShellCopy.sentence(for: error)) }
        }
    }

    func refresh() async { await load() }

    func choose(period: AnalyticsPeriod) async {
        guard period != self.period else { return }
        self.period = period
        await load()
    }

    func choose(project: AnalyticsProjectFilter) async {
        guard project != self.project else { return }
        self.project = project
        await load()
    }

    /// Opens what a line or a number leads to: the tasks behind it, or a task's page.
    func perform(_ action: AnalyticsAction) async {
        switch action {
        case .task(let id): open(task: id)
        case .tasks(let drill): await show(drill)
        }
    }

    /// Reads the tasks behind one figure, under the period, project and time
    /// zone the figures on screen were read with (FR-169).
    func show(_ drill: AnalyticsDrill) async {
        listGeneration += 1
        let mine = listGeneration
        list = TaskList(drill: drill)
        let read = figuresRead ?? (period: period, project: project, timeZone: timeZone)
        do {
            let answer = try await api.analyticsTasks(
                figure: drill.figure, value: drill.value, period: read.period, timeZone: read.timeZone,
                project: read.project)
            guard mine == listGeneration, !Task.isCancelled else { return }
            list?.rows = answer.tasks.map(row)
            list?.total = answer.total == 1
                ? AnalyticsCopy.listOne.text : AnalyticsCopy.listTotal.filled(["count": words.count(answer.total)])
            list?.state = .loaded
        } catch is CancellationError {
            return
        } catch let error as TransportError where error.code == .unauthenticated {
            if mine == listGeneration {
                list = nil
                state = .signedOut
            }
        } catch {
            if mine == listGeneration { list?.state = .failed(ShellCopy.sentence(for: error)) }
        }
    }

    func closeList() {
        listGeneration += 1
        list = nil
    }

    /// Opens a task's page through the app's own navigation.
    func open(task id: UUID) {
        closeList()
        openTask(id)
    }

    private func row(_ row: AnalyticsTaskRow) -> TaskList.Row {
        let measure: String? = if let spend = row.spend {
            words.spend(spend, tokens: row.tokens ?? 0)
        } else if let tokens = row.tokens {
            AnalyticsCopy.tokens.filled(["count": words.count(tokens)])
        } else if let seconds = row.seconds {
            words.duration(seconds)
        } else if let count = row.count {
            words.count(count)
        } else {
            nil
        }
        return TaskList.Row(
            id: row.task.taskID, title: words.task(row.task), state: AnalyticsCopy.state(row.state).text,
            measure: measure)
    }
}
