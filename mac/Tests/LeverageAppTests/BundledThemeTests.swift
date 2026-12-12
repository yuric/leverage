import Foundation
import Testing

@testable import LeverageApp

@Suite("Bundled theme folders (FR-005)")
struct BundledThemeTests {
    @Test("the app ships three complete themes in display order, each usable offline")
    func bundledThemes() async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let themes = await ThemeLoader.discover(bundled: ThemeEntry.bundledRoot, local: local)
        #expect(themes.compactMap { $0.manifest?.name } == ["Deep Blue", "Orbit", "Watercolor"])
        #expect(themes.compactMap { $0.manifest?.base } == ["dark", "dark", "light"])
        for entry in themes {
            #expect(!entry.local)
            #expect(entry.problem == nil)
            let theme = try await ThemeLoader.load(entry)
            #expect(theme.warning == nil)
            #expect(theme.image.width >= 1200)
            let preview = try await ThemeLoader.preview(entry)
            #expect(preview.width >= 200)
        }
    }
}
