import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

@MainActor
@Suite("Imaginarium gallery")
struct ImaginariumGalleryModelTests {
    @Test("a failed read can be retried and shows the fetched entries and version")
    func failedReadAndRetry() async {
        let owner = FakeOwnerAPI()
        owner.script { $0.imaginariumCatalog = { throw URLError(.cannotConnectToHost) } }
        let model = ImaginariumGalleryModel(api: owner)

        #expect(model.state == .loading)
        await model.load()
        #expect(model.state == .failed(.cannotReach))

        let catalog = ImaginariumFixtures.catalog
        owner.script { $0.imaginariumCatalog = { catalog } }
        await model.load()
        #expect(model.state == .loaded(catalog))
        #expect(owner.calls == [FakeCall(.getImaginariumCatalog), FakeCall(.getImaginariumCatalog)])
    }

    @Test("an empty catalog has its own state")
    func emptyCatalog() async {
        let owner = FakeOwnerAPI()
        owner.script {
            $0.imaginariumCatalog = { ImaginariumCatalog(version: 1, categories: [], entries: []) }
        }
        let model = ImaginariumGalleryModel(api: owner)
        await model.load()
        #expect(model.state == .empty)
    }
}
