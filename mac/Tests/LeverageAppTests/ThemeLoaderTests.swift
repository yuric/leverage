import Foundation
import Testing

@testable import LeverageApp

@Suite("Local themes (FR-005)")
struct ThemeLoaderTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var bundled: URL { root.appendingPathComponent("bundled") }
    private var local: URL { root.appendingPathComponent("Themes") }
    private let pixel = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC")!

    @discardableResult
    private func make(_ folder: String, bundled: Bool = false, _ overrides: [String: Any] = [:]) throws -> URL {
        let directory = (bundled ? self.bundled : local).appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let values: [String: Any] = [
            "version": 1, "id": folder, "name": folder, "base": "dark",
            "preview": "preview.png", "artwork": "art.png", "focusX": 0.5, "focusY": 0, "glass": 0.8,
            "surface": "000000", "text": "FFFFFF", "secondary": "DDDDDD", "accent": "88CCFF"
        ]
        try JSONSerialization.data(withJSONObject: values.merging(overrides) { _, new in new })
            .write(to: directory.appendingPathComponent("theme.json"))
        try pixel.write(to: directory.appendingPathComponent("art.png"))
        return directory
    }

    private func discover() async -> [ThemeEntry] {
        await ThemeLoader.discover(bundled: bundled, local: local)
    }

    @Test("local names use the Mac’s sort order, with folder names breaking ties across scans")
    func stableOrder() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try make("z", ["name": "orbit"])
        try make("a", ["name": "orbit"])
        try make("b", ["name": "Orbit"])
        let order = "orbit".localizedStandardCompare("Orbit")
        let expected = order == .orderedAscending ? ["a", "z", "b"]
            : order == .orderedDescending ? ["b", "a", "z"] : ["a", "b", "z"]
        for _ in 0..<2 {
            let entries = await discover()
            #expect(entries.map(\.folder.lastPathComponent) == expected)
        }
    }

    @Test("the signed copy wins, duplicates are blocked together and other local folders follow by name")
    func priority() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try make("Orbit", bundled: true, ["id": "orbit"])
        try make("local", ["id": "orbit"])
        try make("system")
        try make("one", ["id": "same"])
        try make("two", ["id": "same"])
        try make("third", ["name": "Azure"])
        try make("fourth", ["name": "Birch"])
        let entries = await discover()
        #expect(entries.count == 7)
        #expect(entries.filter { $0.problem == nil }.map(\.folder.lastPathComponent) == ["Orbit", "third", "fourth"])
        #expect(entries.filter { $0.problem != nil }.allSatisfy { $0.local })
    }

    @Test("invalid settings, unsupported formats and unreadable palettes stay disabled")
    func validation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try make("newer", ["version": 2])
        try Data(#"{"version":2}"#.utf8).write(to: local.appendingPathComponent("newer/theme.json"))
        try make("too big", ["name": String(repeating: "x", count: 65_536)])
        try make("empty", ["id": " "])
        try make("wrong base", ["base": "system"])
        try make("focus", ["focusX": 2])
        try make("glass", ["glass": 0.5])
        try make("bad hex", ["text": "+abcde"])
        try make("unreadable", ["secondary": "000000"])
        try make("dim links", ["accent": "666666"])
        let entries = await discover()
        #expect(entries.count == 9)
        #expect(entries.allSatisfy { $0.problem != nil })
        #expect(entries.first { $0.folder.lastPathComponent == "newer" }?.problem == "Needs a newer Leverage")
    }

    @Test("only direct child themes and regular local files within each folder are usable")
    func boundaries() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileManager.default
        let valid = try make("valid")
        try make("valid/nested")
        try make("absolute", ["artwork": valid.appendingPathComponent("art.png").path])
        try make("traversal", ["artwork": "../valid/art.png"])
        try make("nul", ["artwork": "art.png\0/extra"])
        try make("remote", ["artwork": "https://example.invalid/art.png"])
        try files.createSymbolicLink(at: local.appendingPathComponent("linked"), withDestinationURL: valid)
        let indirect = try make("indirect", ["artwork": "link/art.png"])
        try files.createSymbolicLink(at: indirect.appendingPathComponent("link"), withDestinationURL: valid)
        let link = try make("link", ["artwork": "linked.png"])
        let art = valid.appendingPathComponent("art.png")
        try files.createSymbolicLink(at: link.appendingPathComponent("linked.png"), withDestinationURL: art)
        let pipe = try make("pipe", ["artwork": "pipe"])
        try #require(mkfifo(pipe.appendingPathComponent("pipe").path, 0o600) == 0)
        let entries = await discover()
        #expect(entries.count == 9)
        #expect(entries.filter { $0.problem == nil }.map(\.manifest?.id) == ["valid"])
        await #expect(throws: (any Error).self) { try await ThemeLoader.load(entries.first { $0.problem != nil }!) }

        // Start from entries that passed discovery, then swap the file and
        // its parent directory for links pointing to a different theme.
        let nested = indirect.appendingPathComponent("link")
        let direct = link.appendingPathComponent("linked.png")
        try files.removeItem(at: nested)
        try files.removeItem(at: direct)
        try files.createDirectory(at: nested, withIntermediateDirectories: false)
        try pixel.write(to: nested.appendingPathComponent("art.png"))
        try pixel.write(to: direct)
        let snapshot = await discover().filter { ["indirect", "link"].contains($0.manifest?.id ?? "") }
        try #require(snapshot.count == 2 && snapshot.allSatisfy { $0.problem == nil })
        try files.removeItem(at: nested)
        try files.removeItem(at: direct)
        try files.createSymbolicLink(at: nested, withDestinationURL: valid)
        try files.createSymbolicLink(at: direct, withDestinationURL: art)
        for entry in snapshot {
            await #expect(throws: ThemeProblem.artwork) { try await ThemeLoader.load(entry) }
        }
    }

    @Test("renames preserve the ID, live file changes are detected and a replaced path cannot escape on load")
    func renameAndReplace() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileManager.default
        let original = try make("original")
        let renamed = local.appendingPathComponent("renamed")
        try files.moveItem(at: original, to: renamed)
        let snapshot = await discover()
        let entry = try #require(snapshot.first)
        #expect(entry.manifest?.id == "original")
        let theme = try await ThemeLoader.load(entry)
        #expect(theme.image.width == 1)
        let art = renamed.appendingPathComponent("art.png")
        try files.removeItem(at: art)
        let outside = root.appendingPathComponent("outside.png")
        try pixel.write(to: outside)
        try files.createSymbolicLink(at: art, withDestinationURL: outside)
        await #expect(throws: (any Error).self) { try await ThemeLoader.load(entry) }
        let rescan = await discover()
        #expect(rescan.first?.problem != nil)
        try files.removeItem(at: art)
        try pixel.write(to: art)
        let restored = await discover()
        #expect(restored.first?.problem == nil)
        #expect(restored.first?.revision != entry.revision)
    }

    @Test("200 local folders, a huge preview and an invalid font leave the chosen artwork usable")
    func optionalAssets() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 1..<200 { try make("extra-\(i)") }
        let directory = try make("chosen", ["font": "bad.otf"])
        try pixel.write(to: directory.appendingPathComponent("bad.otf"))
        // PNG header declaring 20,000 × 20,000 pixels.
        let huge = Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAATiAAAE4gCAIAAABsEtFuAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC")!
        try huge.write(to: directory.appendingPathComponent("preview.png"))
        let entries = await discover()
        #expect(entries.count == 200)
        let entry = try #require(entries.first { $0.manifest?.id == "chosen" })
        #expect(entry.problem == nil)
        await #expect(throws: (any Error).self) { try await ThemeLoader.preview(entry) }
        let theme = try await ThemeLoader.load(entry)
        #expect(theme.font == nil)
        #expect(theme.warning != nil)
        #expect(theme.image.width == 1)
        try huge.write(to: directory.appendingPathComponent("art.png"))
        await #expect(throws: (any Error).self) { try await ThemeLoader.load(entry) }
    }

    @Test("aliases and hard links are rejected even when the underlying bytes make a valid image")
    func aliases() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let art = try make("alias").appendingPathComponent("art.png")
        var info = [UInt8](repeating: 0, count: 32)
        info[8] = 0x80
        try #require(setxattr(art.path, "com.apple.FinderInfo", &info, info.count, 0, 0) == 0)
        let linked = try make("hardlink").appendingPathComponent("art.png")
        try FileManager.default.linkItem(at: linked, to: root.appendingPathComponent("outside.png"))
        let entries = await discover()
        #expect(entries.count == 2)
        #expect(entries.allSatisfy { $0.problem == ThemeProblem.artwork.text })
    }

    @Test("oversized preview and display font stay optional, oversized artwork blocks selection")
    func fileLimits() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let theme = try make("theme", ["font": "face.otf"])
        let tooLarge = try make("large")
        for (directory, name, limit) in [(theme, "preview.png", 2), (theme, "face.otf", 5), (tooLarge, "art.png", 20)] {
            let file = directory.appendingPathComponent(name)
            try pixel.write(to: file)
            try #require(truncate(file.path, off_t((limit << 20) + 1)) == 0)
        }
        let entries = await discover()
        #expect(entries.first?.problem == ThemeProblem.size.text)
        let entry = try #require(entries.last)
        await #expect(throws: ThemeProblem.size) { try await ThemeLoader.preview(entry) }
        let themeResult = try await ThemeLoader.load(entry)
        #expect(themeResult.warning == ThemeProblem.font.text)
    }

    @Test("selected artwork loads even with every preview worker blocked")
    func previewBacklog() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try make("selected")
        let entries = await discover()
        let entry = try #require(entries.first)
        let queues = ThemeLoader.Queues()
        queues.previews.isSuspended = true
        defer { queues.previews.isSuspended = false }
        let theme = try await ThemeLoader.load(entry, queues: queues)
        await #expect(throws: ThemeProblem.timeout) {
            try await ThemeLoader.preview(entry, queues: queues)
        }
        #expect(theme.image.width == 1)
    }

    @Test("a blocked decoder times out without waiting for its result")
    func deadline() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try make("slow")
        let entries = await discover()
        let entry = try #require(entries.first)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        await #expect(throws: ThemeProblem.timeout) {
            try await ThemeLoader.asset(entry, on: OperationQueue()) { _, _ in
                _ = gate.wait(timeout: .now() + 5)
                return 1
            }
        }
    }
}
