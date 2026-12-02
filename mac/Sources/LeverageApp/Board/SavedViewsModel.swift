import Foundation
import LeverageKit
import Observation

@MainActor
@Observable
final class SavedViewsModel {
    /// A time filter changes even when the workspace receives no events.
    static let refreshEvery: Duration = .seconds(45)

    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private var countGeneration = 0
    @ObservationIgnored private var appliedCountGeneration = 0
    @ObservationIgnored private var countOutcomeGeneration = 0
    @ObservationIgnored private var selectionGeneration = 0
    @ObservationIgnored private var appliedSelectionGeneration = 0
    @ObservationIgnored private var eventRefresh: Task<Void, Never>?
    @ObservationIgnored private var moreEvents = false
    @ObservationIgnored private var saveKeys: [SaveViewRequest: IdempotencyKey] = [:]
    @ObservationIgnored private var removeKeys: [UUID: IdempotencyKey] = [:]
    @ObservationIgnored private var reorder: (id: UUID, offset: Int, pending: [SaveViewRequest])?
    private var counts: [ViewWithCount] = []
    private(set) var selectionID: UUID?
    private(set) var selected: ViewTasks?
    private(set) var listFailure: ShellCopy?
    private(set) var selectionFailure: ShellCopy?
    private(set) var writeFailure: ShellCopy?
    private(set) var isBusy = false

    // The open view uses the count from the same read as the displayed tasks.
    var views: [ViewWithCount] {
        counts.map { item in (selected?.view).flatMap { $0.id == item.id ? $0 : nil } ?? item }
    }

    init(api: any OwnerAPI) { self.api = api }

    func select(_ id: UUID?) async {
        guard selectionID != id || selected == nil else { return }
        if selectionID != id {
            selectionID = id
            appliedSelectionGeneration = selectionGeneration
            selected = nil
            selectionFailure = nil
        }
        await loadSelection()
    }

    func refresh() async {
        async let counts: Void = loadCounts()
        async let tasks: Void = loadSelection()
        _ = await (counts, tasks)
    }

    func watch(feed: EventFeed, refreshEvery: Duration = SavedViewsModel.refreshEvery) async {
        let subscription = feed.subscribe { [weak self] _ in self?.scheduleRefresh() }
        defer {
            subscription.cancel()
            eventRefresh?.cancel()
            eventRefresh = nil
        }
        await refresh()
        while !Task.isCancelled {
            do { try await Task.sleep(for: refreshEvery) } catch { return }
            await refresh()
        }
    }

    private func scheduleRefresh() {
        moreEvents = true
        guard eventRefresh == nil else { return }
        eventRefresh = Task { [weak self] in
            guard let self else { return }
            defer { self.eventRefresh = nil }
            while self.moreEvents && !Task.isCancelled {
                self.moreEvents = false
                await self.refresh()
            }
        }
    }

    private func loadCounts() async {
        countGeneration += 1
        let mine = countGeneration
        do {
            let rows = try await api.views().views
            guard !Task.isCancelled, mine > appliedCountGeneration else { return }
            appliedCountGeneration = mine
            counts = rows.sorted {
                if $0.view.position != $1.view.position { return $0.view.position < $1.view.position }
                return $0.id.contractString < $1.id.contractString
            }
            recordCountOutcome(nil, generation: mine)
        } catch {
            guard !Task.isCancelled else { return }
            recordCountOutcome(ShellCopy.sentence(for: error), generation: mine)
        }
    }

    // A later failure belongs to the current read, while the latest successful
    // response supplies the counts until the next successful refresh.
    private func recordCountOutcome(_ failure: ShellCopy?, generation: Int) {
        guard generation > countOutcomeGeneration else { return }
        countOutcomeGeneration = generation
        listFailure = failure
    }

    private func loadSelection() async {
        guard let id = selectionID else { return }
        selectionGeneration += 1
        let mine = selectionGeneration
        do {
            let read = try await api.viewTasks(id: id)
            guard acceptSelectionResponse(id: id, generation: mine) else { return }
            selected = read
            selectionFailure = nil
        } catch {
            guard acceptSelectionResponse(id: id, generation: mine) else { return }
            if (error as? TransportError)?.code == .notFound { selected = nil }
            selectionFailure = ShellCopy.sentence(for: error)
        }
    }

    /// A refresh can start while the first read is still loading. Keep a
    /// completed answer until a newer answer is available for this selection.
    private func acceptSelectionResponse(id: UUID, generation: Int) -> Bool {
        guard selectionID == id, generation > appliedSelectionGeneration, !Task.isCancelled else { return false }
        appliedSelectionGeneration = generation
        return true
    }

    func save(_ request: SaveViewRequest) async -> UUID? {
        guard !isBusy else { return nil }
        isBusy = true
        writeFailure = nil
        defer { isBusy = false }
        do {
            let id = try await write(request)
            await refresh()
            return id
        } catch {
            writeFailure = ShellCopy.sentence(for: error)
            return nil
        }
    }

    func remove(_ id: UUID) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        writeFailure = nil
        defer { isBusy = false }
        let key = removeKeys[id] ?? IdempotencyKey()
        removeKeys[id] = key
        do {
            _ = try await api.removeView(id: id, key: key).completedResult()
            removeKeys[id] = nil
            if selectionID == id { await select(nil) }
            await refresh()
            return true
        } catch {
            if !IdempotencyKey.isKept(after: error) { removeKeys[id] = nil }
            writeFailure = ShellCopy.sentence(for: error)
            return false
        }
    }

    func canMove(_ id: UUID, by offset: Int) -> Bool {
        guard let index = counts.firstIndex(where: { $0.id == id }) else { return false }
        return counts.indices.contains(index + offset)
            || (reorder?.id == id && reorder?.offset == offset)
    }

    func move(_ id: UUID, by offset: Int) async {
        guard !isBusy, let index = counts.firstIndex(where: { $0.id == id }) else { return }
        if reorder?.id != id || reorder?.offset != offset {
            guard counts.indices.contains(index + offset) else { return }
            var ordered = counts.map(\.view)
            ordered.swapAt(index, index + offset)
            let requests = ordered.enumerated().compactMap { newPosition, view in
                view.position == newPosition ? nil : view.request(position: newPosition)
            }
            reorder = (id, offset, requests)
        }
        isBusy = true
        writeFailure = nil
        defer { isBusy = false }
        do {
            while let request = reorder?.pending.first {
                _ = try await write(request)
                reorder?.pending.removeFirst()
            }
            reorder = nil
            await refresh()
        } catch {
            if !IdempotencyKey.isKept(after: error) { reorder = nil }
            writeFailure = ShellCopy.sentence(for: error)
            await refresh()
        }
    }

    private func write(_ request: SaveViewRequest) async throws -> UUID {
        let key = saveKeys[request] ?? IdempotencyKey()
        saveKeys[request] = key
        do {
            let answer = try await api.saveView(request, key: key).completedResult()
            guard let answer else { throw LeverageClientError.invalidBody }
            saveKeys[request] = nil
            return answer.viewID
        } catch {
            if !IdempotencyKey.isKept(after: error) { saveKeys[request] = nil }
            throw error
        }
    }
}

extension SavedView {
    fileprivate func request(position: Int) -> SaveViewRequest {
        .init(id: id, name: name, position: position, filters: filters, layout: layout, grouping: grouping, sorting: sorting)
    }
}
