import AppKit
import SwiftUI
import Testing

@testable import LeverageApp

@MainActor
@Suite("Theme rendering (FR-005)")
struct ThemeRenderingTests {
    private func theme(surface: String = "09243D", accent: String = "98F2FF", serif: Bool = false) throws -> LoadedTheme {
        let manifest = ThemeManifest(
            version: 1, id: surface, name: "Test", base: "dark", preview: "tile.jpg", artwork: "art.jpg",
            focusX: 0.25, focusY: 0.75, glass: 0.6, surface: surface, text: "FFFFFF", secondary: "C2DDEE",
            accent: accent, font: nil, serif: serif)
        let context = try #require(CGContext(
            data: nil, width: 8, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 4))
        return LoadedTheme(manifest: manifest, image: try #require(context.makeImage()), font: nil, warning: nil)
    }

    @Test("fill anchors the subject at its focus, clipping only the excess")
    func crop() throws {
        let loaded = try theme()
        for size in [CGSize(width: 860, height: 560), CGSize(width: 2560, height: 1080)] {
            let frame = loaded.artworkFrame(in: size)
            #expect(frame.contains(CGRect(origin: .zero, size: size)))
            #expect(frame.width == size.width || frame.height == size.height)
            #expect(frame.width == frame.height * 2)
            #expect(frame.minX + frame.width * 0.25 == size.width * 0.25)
            #expect(frame.minY + frame.height * 0.75 == size.height * 0.75)
        }
    }

    @Test("Deep Blue keeps the whale and its eye visible in the minimum and full-screen crops")
    func whale() async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let entries = await ThemeLoader.discover(bundled: ThemeEntry.bundledRoot, local: local)
        let entry = try #require(entries.first { $0.manifest?.id == "deep-blue" })
        let ocean = try await ThemeLoader.load(entry)
        for size in [CGSize(width: 860, height: 560), CGSize(width: 2560, height: 1440)] {
            let window = CGRect(origin: .zero, size: size)
            let art = ocean.artworkFrame(in: size)
            let whale = CGRect(x: art.minX + art.width * 0.44, y: art.minY + art.height * 0.20,
                               width: art.width * 0.54, height: art.height * 0.38)
            let eye = CGPoint(x: art.minX + art.width * 0.55, y: art.minY + art.height * 0.28)
            let visible = whale.intersection(window)
            #expect(window.contains(eye))
            #expect(visible.width * visible.height >= whale.width * whale.height * 0.8)

            // Catch an opaque glass layer covering the actual image. The
            // measured eye region in tide.png must retain texture at both sizes.
            let content = Backdrop().glass(.shell, radius: 18).leverageTheme(ocean)
            let probe = HostedViewProbe(content, width: size.width, height: size.height, scheme: .dark)
            let bitmap = try #require(NSBitmapImageRep(data: probe.picture()))
            var samples = Set<NSColor>()
            for dx in stride(from: -16, through: 16, by: 2) {
                for dy in stride(from: -16, through: 16, by: 2) {
                    let color = try #require(bitmap.colorAt(x: Int(eye.x) + dx, y: Int(eye.y) + dy))
                    samples.insert(color)
                }
            }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
                || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
                #expect(samples.count == 1)
            } else {
                #expect(samples.count > 10, "The artwork is obscured.")
            }
        }
    }

    @Test("the shell darkens bright art until readable and accessibility settings make glass opaque")
    func glass() throws {
        let loaded = try theme()
        #expect(!loaded.manifest.readable(opacity: loaded.manifest.glass))
        let palette = ThemePalette(loaded, reduceTransparency: false, increasedContrast: false)
        #expect(loaded.manifest.readable(opacity: palette.opacity))
        #expect(palette.opacity < 1)
        for (reduce, contrast) in [(true, false), (false, true)] {
            let solid = ThemePalette(loaded, reduceTransparency: reduce, increasedContrast: contrast)
            #expect(solid.opacity == 1)
            var environment = EnvironmentValues()
            environment.themePalette = solid
            #expect(Tokens.Palette.surface.resolve(in: environment).opacity == 1)
            #expect(Tokens.Palette.nav.resolve(in: environment).opacity == 1)
        }
    }

    @Test("only display type changes and the app keeps its status and focus colors")
    func palette() throws {
        var environment = EnvironmentValues()
        environment.colorScheme = .dark
        let focus = Tokens.Palette.focus.resolve(in: environment)
        let stop = Tokens.Tone.stop.foreground.resolve(in: environment)
        let palette = ThemePalette(try theme(serif: true), reduceTransparency: false, increasedContrast: false)
        environment.themePalette = palette
        #expect(palette.titleFont == Font.system(size: Tokens.FontSize.head, weight: .semibold, design: .serif))
        #expect(Tokens.Palette.text.resolve(in: environment) == Color.white.resolve(in: environment))
        #expect(Tokens.Palette.primaryForeground.resolve(in: environment) == Color.black.resolve(in: environment))
        #expect(Tokens.Palette.focus.resolve(in: environment) == focus)
        #expect(Tokens.Tone.stop.foreground.resolve(in: environment) == stop)
    }

    @Observable final class Selection {
        var theme: LoadedTheme?
        var appearances = 0
        var showSheet = false
        var sheetAccent: Color?
        var sheetAppearances = 0
    }

    private struct Sheet: View {
        let selection: Selection
        @Environment(\.themePalette) private var palette
        var body: some View {
            Tokens.Palette.sheet.frame(width: 100, height: 50)
                .onChange(of: palette?.accent, initial: true) { _, accent in selection.sheetAccent = accent }
                .onAppear { selection.sheetAppearances += 1 }
        }
    }

    private struct Sample: View {
        @Bindable var selection: Selection
        var body: some View {
            HStack(spacing: 0) {
                Tokens.Palette.sheet
                Tokens.Palette.primary
            }
            .onAppear { selection.appearances += 1 }
            .spotlightSheet(isPresented: $selection.showSheet) { Sheet(selection: selection) }
            .leverageTheme(selection.theme)
        }
    }

    @Test("switching between dark themes redraws existing controls without reappearing")
    func switching() throws {
        let selection = Selection()
        let probe = HostedViewProbe(Sample(selection: selection), width: 200, height: 80, scheme: .dark)
        let plain = try probe.picture()
        selection.theme = try theme()
        probe.settle()
        let ocean = try probe.picture()
        #expect(ocean != plain)
        selection.theme = try theme(surface: "161028", accent: "E6B4FA")
        probe.settle()
        #expect(try probe.picture() != ocean)
        selection.theme = nil
        probe.settle()
        #expect(try probe.picture() == plain)
        #expect(selection.appearances == 1)
    }

    @Test("an open sheet receives a new palette without dismissal")
    func openSheet() throws {
        let selection = Selection()
        selection.theme = try theme()
        let probe = HostedViewProbe(Sample(selection: selection), width: 200, height: 120, scheme: .dark)
        selection.showSheet = true
        probe.settle()
        let original = try #require(selection.sheetAccent)
        selection.theme = try theme(surface: "161028", accent: "E6B4FA")
        probe.settle()
        #expect(selection.sheetAccent != nil)
        #expect(selection.sheetAccent != original)
        #expect(selection.sheetAppearances == 1)
        selection.showSheet = false
        probe.settle()
    }
}
