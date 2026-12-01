import Foundation
import LeverageKit
import Testing

@testable import LeverageApp

@Suite("ImaginariumCatalog")
struct ImaginariumCatalogTests {
    @Test("search and categories can be used together")
    func filteredEntries() {
        let catalog = ImaginariumFixtures.catalog
        let app = ImaginariumFixtures.app
        #expect(catalog.filteredEntries(category: app.category, search: "  POCKET ").map(\.id) == [app.id])
        #expect(catalog.filteredEntries(category: app.category, search: "calm").map(\.id) == [app.id])
        #expect(catalog.filteredEntries(category: "pictures", search: "pocket").isEmpty)
        #expect(catalog.filteredEntries(category: nil, search: "  ") == catalog.entries)
    }

    @Test("search also finds prompts by the name of their category, as each tile's chip shows it")
    func searchByCategoryName() {
        let catalog = ImaginariumFixtures.catalog
        let picture = ImaginariumFixtures.picture
        let app = ImaginariumFixtures.app
        #expect(catalog.filteredEntries(category: nil, search: " Pictures ").map(\.id) == [picture.id])
        #expect(catalog.filteredEntries(category: nil, search: " APPS ").map(\.id) == [app.id])
        #expect(catalog.filteredEntries(category: "apps", search: "pictures").isEmpty)
    }

    @Test("an entry that needs something the app does not know does not decode")
    func unknownNeed() {
        let json = """
            {"version": 1, "categories": [{"id": "apps", "name": "Apps"}], "entries": [{"id": "x", "category": "apps",
            "title": "X", "description": "X.", "minutes": 5, "fills": [{"key": "a", "label": "A", "default": "a"}],
            "prompt": "{a}", "done_when": ["One", "Two"], "needs": ["a_spaceship"], "image": "YWJj"}]}
            """
        #expect(throws: DecodingError.self) { try LeverageJSON.decoder().decode(ImaginariumCatalog.self, from: Data(json.utf8)) }
    }

    @Test("the filled prompt uses the owner's values, and the defaults for the rest")
    func filledPrompt() {
        let entry = ImaginariumCatalog.Entry(
            id: "pocket-to-do", category: "apps", title: "Pocket to-do", description: "A calm to-do app.",
            minutes: 40,
            fills: [.init(key: "look", label: "Look", defaultValue: "paper"), .init(key: "extra", label: "E", defaultValue: "tags")],
            prompt: "Styled like {look}, with {extra}; {look} again.", doneWhen: ["It opens", "Tasks are kept"],
            needs: [], image: Data())
        #expect(entry.filledPrompt() == "Styled like paper, with tags; paper again.")
        #expect(entry.filledPrompt(["look": "a bullet journal"]) == "Styled like a bullet journal, with tags; a bullet journal again.")
        #expect(entry.filledPrompt(["look": "{extra}"]) == "Styled like {extra}, with tags; {extra} again.")
    }
}
