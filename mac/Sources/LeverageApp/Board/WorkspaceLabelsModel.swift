import Foundation
import LeverageKit
import Observation

@MainActor
@Observable
final class WorkspaceLabelsModel {
    enum Change: Hashable {
        case create(LabelRequest)
        case edit(UUID, LabelRequest)
        case remove(UUID)
    }

    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var keys: [Change: IdempotencyKey] = [:]
    private(set) var labels: [WorkspaceLabel] = []
    private(set) var isReading = false
    private(set) var isBusy = false
    private(set) var readFailure: ShellCopy?
    private(set) var writeFailure: ShellCopy?

    init(api: any OwnerAPI) { self.api = api }

    func load() async {
        revision += 1
        let mine = revision
        isReading = true
        defer { if revision == mine { isReading = false } }
        do {
            let response = try await api.labels()
            guard revision == mine, !Task.isCancelled else { return }
            labels = response.labels
            readFailure = nil
        } catch {
            guard revision == mine, !Task.isCancelled else { return }
            readFailure = ShellCopy.sentence(for: error)
        }
    }

    func perform(_ change: Change) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        writeFailure = nil
        defer { isBusy = false }
        let key = keys[change] ?? IdempotencyKey()
        keys[change] = key
        do {
            switch change {
            case .create(let request): _ = try await api.createLabel(request, key: key).completedResult()
            case .edit(let id, let request): _ = try await api.changeLabel(id: id, request, key: key).completedResult()
            case .remove(let id): _ = try await api.removeLabel(id: id, key: key).completedResult()
            }
            keys[change] = nil
            await load()
            return true
        } catch {
            if !IdempotencyKey.isKept(after: error) { keys[change] = nil }
            writeFailure = ShellCopy.sentence(for: error)
            return false
        }
    }
}
