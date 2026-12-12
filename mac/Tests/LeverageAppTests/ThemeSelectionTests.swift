import AppKit
import Foundation
import SwiftUI
import Testing

@testable import LeverageApp

@MainActor
@Suite("Theme selection (FR-005)")
struct ThemeSelectionTests {
    private let name = "leverage-themes-\(UUID().uuidString)"
    private var defaults: UserDefaults { UserDefaults(suiteName: name)! }

    @Test("ordinary preferences survive upgrades and an explicit choice clears an unavailable theme")
    func upgrade() async {
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(ThemeSelection(defaults: defaults).appearance == .system)
        for appearance in AppAppearance.allCases {
            defaults.set(appearance.rawValue, forKey: "appAppearance")
            #expect(ThemeSelection(defaults: defaults).appearance == appearance)
        }
        defaults.set("missing", forKey: "appThemeID")
        let model = ThemeSelection(defaults: defaults, discover: { [] })
        #expect(model.appearance == .dark)
        await model.refresh()
        #expect(model.appearance == .system)
        #expect(defaults.string(forKey: "appAppearance") == "dark")
        model.choose(.system)
        #expect(defaults.string(forKey: "appAppearance") == "system")
        #expect(defaults.string(forKey: "appThemeID") == nil)
    }

    private func entry(_ id: String, folder: String? = nil, base: String = "dark") -> ThemeEntry {
        let theme = ThemeManifest(version: 1, id: id, name: id, base: base, preview: "preview.jpg", artwork: "art.jpg",
                                  focusX: 0.5, focusY: 0.5, glass: 0.8, surface: "000000", text: "FFFFFF",
                                  secondary: "DADADA", accent: "ABDCDC", font: nil, serif: nil)
        return ThemeEntry(folder: FileManager.default.temporaryDirectory.appending(path: folder ?? id),
                          local: true, manifest: theme, problem: nil)
    }

    private func fixture(_ entry: ThemeEntry) throws -> LoadedTheme {
        let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return LoadedTheme(manifest: try #require(entry.manifest), image: try #require(context.makeImage()),
                           font: nil, warning: nil)
    }

    @Test("changes across two dark themes apply, a bad load keeps the old choice, and light saves the matching base")
    func changeTheme() async throws {
        defer { defaults.removePersistentDomain(forName: name) }
        let blue = entry("deep-blue"), orbit = entry("orbit"), paper = entry("paper", base: "light"), bad = entry("bad")
        let model = ThemeSelection(defaults: defaults, discover: { [blue, orbit, paper, bad] }) { entry in
            if entry.id == bad.id { throw CocoaError(.fileReadCorruptFile) }
            return try fixture(entry)
        }
        await model.refresh()
        for theme in [blue, orbit] {
            await model.choose(theme)?.value
            #expect(model.activeTheme?.manifest.id == theme.manifest?.id)
            #expect(model.appearance == .dark)
            #expect(defaults.string(forKey: "appAppearance") == "dark")
            #expect(defaults.string(forKey: "appThemeID") == theme.manifest?.id)
        }
        await model.choose(bad)?.value
        #expect(model.activeTheme?.manifest.id == "orbit")
        #expect(model.problems[bad.id] != nil)
        #expect(defaults.string(forKey: "appThemeID") == "orbit")
        #expect(defaults.string(forKey: "appAppearance") == "dark")
        await model.choose(paper)?.value
        #expect(model.appearance == .light)
        #expect(defaults.string(forKey: "appAppearance") == "light")
        #expect(defaults.string(forKey: "appThemeBase") == "light")
        model.choose(.dark)
        #expect(defaults.string(forKey: "appThemeBase") == nil)
        #expect(model.activeTheme == nil)
        #expect(defaults.string(forKey: "appThemeID") == nil)
    }

    @Test("a later appearance change from an older build replaces the saved theme")
    func downgrade() async {
        defer { defaults.removePersistentDomain(forName: name) }
        let orbit = entry("orbit")
        let original = ThemeSelection(defaults: defaults, discover: { [orbit] }, load: fixture)
        await original.refresh()
        await original.choose(orbit)?.value
        #expect(defaults.string(forKey: "appThemeBase") == "dark")
        defaults.set("light", forKey: "appAppearance")
        let upgraded = ThemeSelection(defaults: defaults, discover: { [orbit] }, load: fixture)
        #expect(upgraded.appearance == .light)
        await upgraded.refresh()
        #expect(upgraded.appearance == .light)
        #expect(upgraded.activeTheme == nil)
        #expect(upgraded.notice == nil)
        #expect(defaults.string(forKey: "appThemeID") == nil)
        #expect(defaults.string(forKey: "appThemeBase") == nil)
    }

    @Test("the saved base appears until restoration fails, and a bad image leaves the preferences intact")
    func failedArtwork() async {
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("orbit", forKey: "appThemeID")
        defaults.set("dark", forKey: "appAppearance")
        defaults.set("dark", forKey: "appThemeBase")
        let orbit = entry("orbit")
        let model = ThemeSelection(defaults: defaults, discover: { [orbit] }) { _ in
            throw CocoaError(.fileReadCorruptFile)
        }
        #expect(model.appearance == .dark)
        await model.refresh()
        #expect(model.appearance == .system)
        #expect(model.notice != nil)
        #expect(defaults.string(forKey: "appThemeID") == "orbit")
        #expect(defaults.string(forKey: "appAppearance") == "dark")
        #expect(defaults.string(forKey: "appThemeBase") == "dark")
    }

    @Test("a rescan keeps loaded artwork, a failed launch keeps the ID and a later launch finds a renamed folder")
    func recover() async {
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("custom", forKey: "appThemeID")
        defaults.set("dark", forKey: "appAppearance")
        let theme = entry("custom")
        var available = [theme]
        func launch() async -> ThemeSelection {
            let model = ThemeSelection(defaults: defaults, discover: { available }, load: fixture)
            await model.refresh()
            return model
        }
        let original = await launch()
        #expect(original.activeTheme?.manifest.id == "custom")
        #expect(original.notice == nil)
        available[0].revision = [2]
        await original.refresh()
        #expect(original.notice != nil)
        available = []
        await original.refresh()
        #expect(original.notice != nil)
        #expect(original.activeTheme?.manifest.id == "custom")
        let missing = await launch()
        #expect(missing.appearance == .system)
        #expect(missing.notice != nil)
        #expect(defaults.string(forKey: "appThemeID") == "custom")
        #expect(defaults.string(forKey: "appAppearance") == "dark")
        available = [entry("custom", folder: "renamed")]
        let restored = await launch()
        #expect(restored.activeTheme?.manifest.id == "custom")
        #expect(restored.notice == nil)
    }

    @Test("a late result from an earlier choice cannot replace the latest choice")
    func latestWins() async {
        defer { defaults.removePersistentDomain(forName: name) }
        let blue = entry("deep-blue"), orbit = entry("orbit")
        let (started, signal) = AsyncStream<Void>.makeStream()
        var release: CheckedContinuation<Void, Never>?
        let model = ThemeSelection(defaults: defaults, discover: { [blue, orbit] }) { entry in
            if entry.id == blue.id {
                await withCheckedContinuation { continuation in
                    release = continuation
                    signal.finish()
                }
            }
            return try fixture(entry)
        }
        await model.refresh()
        let pending = model.choose(blue)
        for await _ in started {}
        await model.choose(orbit)?.value
        release?.resume()
        await pending?.value
        #expect(model.activeTheme?.manifest.id == "orbit")
        #expect(defaults.string(forKey: "appThemeID") == "orbit")
    }
}
