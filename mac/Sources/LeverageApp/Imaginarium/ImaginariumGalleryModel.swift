import LeverageKit
import Observation

@MainActor
@Observable
final class ImaginariumGalleryModel {
    enum State: Equatable {
        case loading, empty
        case loaded(ImaginariumCatalog)
        case failed(ShellCopy)
    }

    private(set) var state: State = .loading
    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private var loadGeneration = 0

    init(api: any OwnerAPI) {
        self.api = api
    }

    func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        state = .loading
        do {
            let catalog = try await api.imaginariumCatalog()
            guard !Task.isCancelled, loadGeneration == generation else { return }
            state = catalog.entries.isEmpty ? .empty : .loaded(catalog)
        } catch {
            guard !Task.isCancelled, loadGeneration == generation else { return }
            state = .failed(ShellCopy.sentence(for: error))
        }
    }
}
