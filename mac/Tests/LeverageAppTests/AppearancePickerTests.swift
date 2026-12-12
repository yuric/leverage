import AppKit
import SwiftUI
import Testing

@testable import LeverageApp

@Suite("Appearance picker (FR-005)")
@MainActor
struct AppearancePickerTests {
    @Test("arrow keys move focus without applying, Return and Space select, and broken folders explain why")
    func navigate() async throws {
        let name = "leverage-grid-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ThemeSelection(defaults: defaults, discover: {
            await ThemeLoader.discover(bundled: ThemeEntry.bundledRoot, local: root)
        })
        await model.refresh()
        #expect(AppearanceChoice.choices(model.entries).map(\.title) ==
                ["Same as this Mac", "Light", "Dark", "Deep Blue", "Orbit", "Watercolor"])
        let view = AppearanceSettingsView(model: model)
        let probe = HostedViewProbe(view, width: 460, height: 380)
        func press(_ character: String, code: UInt16) async throws {
            let key = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: probe.window.windowNumber,
                context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false,
                keyCode: code))
            probe.window.sendEvent(key)
            probe.settle(0.05)
            // Yield the main actor to the decoder's completion before the next key.
            for _ in 0..<250 {
                if model.pending == nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            probe.settle(0.05)
        }
        try await press("\u{F701}", code: 125)
        #expect(defaults.string(forKey: "appThemeID") == nil)
        try await press(" ", code: 49)
        #expect(model.activeTheme?.manifest.id == "deep-blue")
        try await press("\u{F703}", code: 124)
        #expect(model.activeTheme?.manifest.id == "deep-blue")
        try await press("\r", code: 36)
        #expect(model.activeTheme?.manifest.id == "orbit")

        let orbit = try #require(model.entries.compactMap(\.manifest).first { $0.id == "orbit" })
        for index in 1...9 {
            let folder = root.appending(path: "Folder-\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if index < 3 {
                try Data(#"{"version":2}"#.utf8).write(to: folder.appending(path: "theme.json"))
            } else {
                let source = ThemeEntry.bundledRoot.appending(path: "Orbit")
                let json = try String(contentsOf: source.appending(path: "theme.json"), encoding: .utf8)
                    .replacingOccurrences(of: "\"orbit\"", with: "\"night-\(index)\"")
                    .replacingOccurrences(of: "\"Orbit\"", with: "\"Night \(index)\"")
                try Data(json.utf8).write(to: folder.appending(path: "theme.json"))
                for filename in [orbit.preview, orbit.artwork] {
                    try FileManager.default.copyItem(at: source.appending(path: filename), to: folder.appending(path: filename))
                }
            }
        }
        await model.refresh()
        probe.settle()
        try await press("\u{F701}", code: 125)
        try await press("\r", code: 36)
        #expect(model.activeTheme?.manifest.id == "orbit")
        #expect(try probe.lines().map(\.text).joined(separator: " ").contains("Needs a newer Leverage"))
        try await press("\u{F703}", code: 124)
        try await press("\u{F701}", code: 125)
        try await press("\u{F701}", code: 125)
        try await press(" ", code: 49)
        #expect(model.activeTheme?.manifest.id == "night-9")
        await model.refresh()
        probe.settle()
        #expect(try probe.lines().contains { $0.text.contains("Night 9") })
    }
}
