import AppKit
import Foundation
import LeverageKit
import Observation

/// Tells the owner each time a Needs you item opens, and keeps the count on
/// the Needs you tab (HM-27 to HM-31).
///
/// It keeps a cursor, the highest `inbox.opened` position it announced, in
/// the cursor store, so that it outlives the app (HM-29). At start it checks
/// that the cursor is of this log (a restore or a lost volume makes another
/// one, whose positions start lower) and otherwise starts again from 0. It reads
/// the open items: each above the cursor is announced, and with no stored
/// cursor every open item is. While the app runs it long-polls `list_inbox`
/// from the cursor, and is handed the events of the shared tail: an
/// `inbox.opened` above the cursor whose item the read no longer returns
/// opened and was settled between two looks, and is announced once from the
/// event. The cursor moves only after the notification is handed over.
@MainActor
@Observable
final class InboxWatcher {
    enum Permission: Equatable, Sendable { case unknown, given, notGiven }

    /// How many items are open.
    var openCount: Int { openItems.count }
    private(set) var openItems: [InboxItem] = []
    private(set) var openItemNames = NeedsYouNames()
    private(set) var permission: Permission = .unknown

    /// The line the Needs you screen carries when notifications are off (HM-28).
    var notificationsAreOff: Bool { permission == .notGiven }

    @ObservationIgnored private let owner: any OwnerAPI
    @ObservationIgnored private let notifier: any Notifying
    @ObservationIgnored private let store: any InboxCursorStoring
    @ObservationIgnored private let select: @MainActor () -> Void
    @ObservationIgnored private let waitSeconds: Int
    @ObservationIgnored private let idleDelay: Duration
    @ObservationIgnored private let retryDelay: Duration
    @ObservationIgnored private let log = Log(component: "inbox")
    @ObservationIgnored private var cursor: Int?
    @ObservationIgnored private var announced: Set<UUID> = []
    @ObservationIgnored private var missingNames: Set<NameSource> = []
    @ObservationIgnored private var asked = false
    @ObservationIgnored private var permissionRead = 0
    @ObservationIgnored private var chain: Task<Void, Never>?
    @ObservationIgnored private var subscription: EventFeed.Subscription?

    init(
        owner: any OwnerAPI, notifier: any Notifying, cursor: any InboxCursorStoring,
        select: @escaping @MainActor () -> Void, waitSeconds: Int = 25, idleDelay: Duration = .milliseconds(500),
        retryDelay: Duration = .seconds(2)
    ) {
        self.owner = owner
        self.notifier = notifier
        self.store = cursor
        self.select = select
        self.waitSeconds = waitSeconds
        self.idleDelay = idleDelay
        self.retryDelay = retryDelay
    }

    // MARK: the loop

    /// Asks for permission once, reads the inbox, then waits for new items
    /// until the task is cancelled. A click on a notification opens the
    /// Needs you tab while it runs.
    func run(activationCenter: NotificationCenter = .default) async {
        let select = select
        notifier.onClick { _ in Task { @MainActor in select() } }
        let (activations, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = activationCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { _ in signal.yield() }
        defer {
            activationCenter.removeObserver(observer)
            signal.finish()
            notifier.onClick(nil)
        }
        async let _: Void = refreshOnActivation(activations)
        await start()
        while !Task.isCancelled {
            let ok = await waitForNewItems()
            if Task.isCancelled { return }
            switch ok {
            case .ended: return
            case .news:
                if await !catchUp() { try? await Task.sleep(for: retryDelay) }
            case .nothing: try? await Task.sleep(for: idleDelay)
            case .failed: try? await Task.sleep(for: retryDelay)
            }
        }
    }

    private enum Wait { case news, nothing, failed, ended }

    private func waitForNewItems() async -> Wait {
        do {
            let page = try await owner.listInbox(afterSeq: currentCursor(), wait: waitSeconds)
            return page.items.isEmpty ? .nothing : .news
        } catch is CancellationError {
            return .ended
        } catch let error as URLError where error.code == .cancelled {
            return .ended
        } catch let error as TransportError where error.code == .unauthenticated {
            // The session ended; the app returns to Sign in.
            return .ended
        } catch {
            return .failed
        }
    }

    /// Asks for permission, once, checks the stored cursor against the log,
    /// and reads the inbox.
    func start() async {
        if !asked {
            asked = true
            permission = await notifier.requestPermission() ? .given : .notGiven
        }
        await checkStoredCursor()
        await catchUp()
    }

    private func refreshOnActivation(_ activations: AsyncStream<Void>) async {
        for await _ in activations {
            await refreshPermission()
        }
    }

    private func refreshPermission() async {
        // Wait for the first permission request to settle. An inbox read
        // and an activation can overlap, so only the latest read can apply.
        guard permission != .unknown else { return }
        permissionRead += 1
        let read = permissionRead
        let granted = await notifier.isPermitted()
        guard !Task.isCancelled, read == permissionRead else { return }
        permission = granted ? .given : .notGiven
    }

    /// The stored cursor is the position of an `inbox.opened` this watcher
    /// announced. After a restore or a lost volume the log is another one,
    /// whose positions start lower, so a new item would sit below the cursor
    /// and never be announced. A cursor the log has no event at or after,
    /// or whose own position holds another kind of event, is of another log:
    /// it goes back to 0, so every open item is announced. A log that
    /// cannot be read keeps the cursor as it is.
    private func checkStoredCursor() async {
        let stored = currentCursor()
        guard stored > 0 else { return }
        let page: EventsPage
        do {
            page = try await owner.events(afterSeq: stored - 1, limit: 1, wait: nil)
        } catch {
            return
        }
        if let first = page.events.first, first.seq != stored || first.type == .inboxOpened { return }
        log.info("the stored inbox cursor is not of this log; every open item is announced")
        cursor = 0
        do {
            try store.save(0)
        } catch {
            log.warning("the inbox cursor could not be kept: \(error.localizedDescription)")
        }
    }

    /// Shows the shared tail's inbox events to the watcher.
    func attach(to feed: EventFeed) {
        subscription?.cancel()
        subscription = feed.subscribe { [weak self] events in
            Task { await self?.handle(events: events) }
        }
    }

    func detach() {
        subscription?.cancel()
        subscription = nil
    }

    // MARK: looking

    /// Reads every open item, sets the count, and announces each one above the
    /// cursor that was not announced yet.
    @discardableResult
    func catchUp() async -> Bool { await serially { await self.look(events: []) } }

    /// An inbox event reads the open items again; an `inbox.opened` above the
    /// cursor whose item the read does not return is announced from the event.
    func handle(events: [EventRecord]) async {
        let relevant = events.filter {
            $0.type == .inboxOpened || $0.type == .inboxResolved || $0.type == .inboxRevised
        }
        guard !relevant.isEmpty else { return }
        _ = await serially { await self.look(events: relevant) }
    }

    private func currentCursor() -> Int {
        if let cursor { return cursor }
        let loaded = store.load()
        cursor = loaded
        return loaded
    }

    /// One look at a time: two looks at once would announce an item twice.
    private func serially(_ work: @escaping @MainActor () async -> Bool) async -> Bool {
        let previous = chain
        let next = Task { @MainActor () -> Bool in
            await previous?.value
            return await work()
        }
        chain = Task { _ = await next.value }
        return await next.value
    }

    private enum Pending {
        case open(InboxItem)
        case settled(EventRecord, id: UUID)

        var seq: Int {
            switch self {
            case .open(let item): item.openedSeq
            case .settled(let event, _): event.seq
            }
        }
    }

    private enum NameSource: Hashable {
        case title(UUID), account(UUID), detail(NeedsYouNames.Detail)

        static func needed(for items: [InboxItem]) -> Set<Self> {
            var sources = Set(items.compactMap(NeedsYouWords.taskID).map(Self.title))
            sources.formUnion(items.compactMap(NeedsYouWords.credentialID).map(Self.account))
            sources.formUnion(items.flatMap(NeedsYouNames.details).map(Self.detail))
            return sources
        }
    }

    /// Several names can come from the same board or credentials request.
    /// Share its answer, including a failure, for this inbox read.
    private struct Lookup<Value> {
        private var result: Result<Value, Error>?

        mutating func get(_ read: () async throws -> Value) async throws -> Value {
            if let result { return try result.get() }
            do {
                let value = try await read()
                result = .success(value)
                return value
            } catch {
                result = .failure(error)
                throw error
            }
        }
    }

    private struct NameRefresh {
        var names: NeedsYouNames
        private(set) var failed: Set<NameSource> = []
        private var attempted: Set<NameSource> = []
        private var board = Lookup<[UUID: String]>()
        private var credentials = Lookup<[UUID: CredentialWithReading]>()

        init(names: NeedsYouNames) { self.names = names }

        mutating func boardTitle(_ id: UUID, from owner: any OwnerAPI) async throws -> String? {
            try await board.get { try await NeedsYouNames.taskTitles(in: owner.board()) }[id]
        }

        mutating func read(_ items: [InboxItem], retry: Set<NameSource> = [], from owner: any OwnerAPI) async {
            var sources = NameSource.needed(for: items)
            // When a changed item shares an open item's page, its current title
            // will come from that page.
            for id in items.compactMap(NeedsYouWords.taskID) where names.pages[id] != nil {
                sources.insert(.detail(.page(id)))
            }
            sources.formUnion(retry)
            // A page also supplies the title, so read details before the board.
            for case let .detail(detail) in sources { await read(.detail(detail), from: owner) }
            for source in sources { await read(source, from: owner) }
        }

        private mutating func read(_ source: NameSource, from owner: any OwnerAPI) async {
            guard attempted.insert(source).inserted else { return }
            do {
                switch source {
                case .title(let id):
                    if names.pages[id] == nil { names.tasks[id] = try await boardTitle(id, from: owner) }
                case .account(let id):
                    names.credentials[id] = try await credentials.get {
                        try await NeedsYouNames.credentials(in: owner.credentials())
                    }[id]
                case .detail(let detail):
                    try await names.read(detail, from: owner)
                    if case .page(let id) = detail { keepPageTitle(for: id) }
                }
            } catch let error as TransportError where error.code == .notFound {
                switch source {
                case .detail(.page(let id)):
                    names.pages[id] = nil
                    keepPageTitle(for: id)
                case .title(let id): names.tasks[id] = nil
                case .account(let id): names.credentials[id] = nil
                case .detail(.seats): names.seats = [:]
                case .detail(.projects): names.projects = [:]
                case .detail(.orchestrator): break
                }
            } catch {
                if Self.canRetry(error) { failed.insert(source) }
            }
        }

        // The title can outlive the full page if another open item uses it.
        private mutating func keepPageTitle(for id: UUID) {
            names.tasks[id] = names.pages[id]?.task.title
            attempted.insert(.title(id))
            failed.remove(.title(id))
        }

        private static func canRetry(_ error: Error) -> Bool {
            switch error {
            case let error as URLError: error.code != .cancelled
            case let error as TransportError: error.code == .serviceUnavailable
            case LeverageClientError.unexpectedStatus(let status): status == 429 || status >= 500
            default: false
            }
        }

        mutating func keepNames(of items: [InboxItem]) {
            let tasks = Set(items.compactMap(NeedsYouWords.taskID))
            let credentials = Set(items.compactMap(NeedsYouWords.credentialID))
            let details = Set(items.flatMap(NeedsYouNames.details))
            names.tasks = names.tasks.filter { tasks.contains($0.key) }
            names.pages = names.pages.filter { details.contains(.page($0.key)) }
            names.credentials = names.credentials.filter { credentials.contains($0.key) }
            if !details.contains(.seats) { names.seats = [:] }
            if !details.contains(.projects) { names.projects = [:] }
        }
    }

    private func look(events: [EventRecord]) async -> Bool {
        let items: [InboxItem]
        do {
            items = try await owner.listInbox(afterSeq: nil, wait: nil).items.filter { $0.state == .open }
        } catch {
            if !(error is CancellationError) { log.warning("the inbox could not be read: \(error.localizedDescription)") }
            return false
        }
        let previous = Dictionary(uniqueKeysWithValues: openItems.map { ($0.id, $0) })
        openItems = items
        await refreshPermission()

        let above = currentCursor()
        let fresh = items.filter { $0.openedSeq > above && !announced.contains($0.id) }
        let open = Set(items.map(\.id))
        var pending = fresh.map(Pending.open)
        pending += events.compactMap { event in
            guard event.type == .inboxOpened, event.seq > above, let id = event.subjectID,
                  !open.contains(id), !announced.contains(id)
            else { return nil }
            return .settled(event, id: id)
        }

        // Resolve what each notification names, then give it to the system.
        // Names for items already announced can wait until notices are sent.
        var refresh = NameRefresh(names: openItemNames)
        for one in pending.sorted(by: { $0.seq < $1.seq }) {
            switch one {
            case .open(let item):
                await refresh.read([item], from: owner)
                await announce(
                    id: item.id, seq: one.seq, title: NeedsYouWords.heading(for: item, names: refresh.names),
                    body: NeedsYouWords.body(for: item, names: refresh.names))
            case .settled(let event, let id):
                guard !announced.contains(id) else { continue }
                let kind = event.payload["kind"]?.stringValue.flatMap(NeedsYouItem.init(rawValue:))
                var body = NeedsYouCopy.settledBeforeYouSaw.text
                if kind != .agentTasksAtLimit, kind != .agentRestartFailed {
                    var title: String?
                    if let id = event.taskID { title = try? await refresh.boardTitle(id, from: owner) }
                    body = "\(NeedsYouNames.displayTitle(title)). \(body)"
                }
                await announce(id: id, seq: one.seq, title: NeedsYouWords.settledHeading(kind: kind), body: body)
            }
        }

        let freshIDs = Set(fresh.map(\.id))
        let revised = Set(events.filter { $0.type == .inboxRevised }.compactMap(\.subjectID))
        let changed = items.filter { !freshIDs.contains($0.id) && (previous[$0.id] != $0 || revised.contains($0.id)) }
        let needed = NameSource.needed(for: items)
        await refresh.read(changed, retry: missingNames.intersection(needed), from: owner)
        missingNames = refresh.failed.intersection(needed)
        refresh.keepNames(of: items)
        openItemNames = refresh.names
        return true
    }

    private func announce(id: UUID, seq: Int, title: String, body: String) async {
        guard !announced.contains(id) else { return }
        await notifier.post(OwnerNotification(itemID: id, title: title, body: body))
        announced.insert(id)
        // The cursor moves after the notification was handed over.
        let next = max(cursor ?? 0, seq)
        cursor = next
        do {
            try store.save(next)
        } catch {
            log.warning("the inbox cursor could not be kept: \(error.localizedDescription)")
        }
    }
}
