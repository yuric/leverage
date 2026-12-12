import SwiftUI

/// Resolve the manifest once for each window. Existing controls, including
/// controls already on a sheet, pick up changes through their color tokens.
struct ThemePalette: Sendable {
    let titleFont: Font
    let text, secondary, accent, onAccent, surface, card, nav, inset, selected, line: Color
    let opacity: Double

    init(_ theme: LoadedTheme, reduceTransparency: Bool, increasedContrast: Bool) {
        let manifest = theme.manifest
        let solid = reduceTransparency || increasedContrast
        let dark = manifest.base == "dark"

        // Preserve as much detail as possible without relying on which part
        // of the artwork happens to be behind a label at this window size.
        var glass = solid ? 1 : manifest.glass
        while glass < 1 && !manifest.readable(opacity: glass) {
            glass = min(1, glass + 0.01)
        }
        opacity = glass

        let ink = dark ? Color.white : Color.black
        text = increasedContrast ? ink : Color(nsColor: NSColor(themeRGB: manifest.text))
        secondary = increasedContrast ? ink : Color(nsColor: NSColor(themeRGB: manifest.secondary))
        let tint = NSColor(themeRGB: manifest.accent)
        accent = Color(nsColor: tint)
        onAccent = manifest.lightAccentText ? .white : .black
        let base = NSColor(themeRGB: manifest.surface)
        surface = Color(nsColor: base)
        card = surface.opacity(solid ? 1 : 0.62)
        nav = surface.opacity(solid ? 1 : 0.55)
        line = ink.opacity(increasedContrast ? 0.76 : 0.23)
        // The selected account row also carries a plan or a payment
        // warning. Keep its surface on the same side of the contrast
        // threshold as the rest of the sidebar.
        func tinted(_ fraction: Double) -> Color {
            let amount = manifest.readable(opacity: 1 - fraction) ? fraction : 0
            return Color(nsColor: base.blended(withFraction: amount, of: tint) ?? base)
        }
        inset = tinted(0.08)
        selected = tinted(0.20)

        if let font = theme.font {
            titleFont = Font(CTFontCreateCopyWithAttributes(font, Tokens.FontSize.head, nil, nil))
        } else {
            titleFont = .system(size: Tokens.FontSize.head, weight: .semibold,
                                design: manifest.serif == true ? .serif : .default)
        }
    }
}

extension EnvironmentValues {
    @Entry var themePalette: ThemePalette?
}

private extension NSColor {
    convenience init(themeRGB: String) {
        self.init(hex: UInt32(themeRGB, radix: 16) ?? 0)
    }
}

/// Keep the original light/dark pair as the fallback, with no process-wide
/// mutable colors or dependence on the base appearance changing.
struct ThemeColor: ShapeStyle, Hashable {
    let standard: Color
    let key: KeyPath<ThemePalette, Color> & Sendable

    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        let color = environment.themePalette?[keyPath: key] ?? standard
        return color.resolve(in: environment)
    }
}

extension LoadedTheme {
    /// Scale to fill while keeping the focal point at the same relative
    /// position in the window. Never stretch the image or expose an edge.
    func artworkFrame(in size: CGSize) -> CGRect {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let scale = max(size.width / width, size.height / height)
        return CGRect(
            x: (size.width - width * scale) * manifest.focusX,
            y: (size.height - height * scale) * manifest.focusY,
            width: width * scale, height: height * scale)
    }
}

private struct ThemePresentation: ViewModifier {
    let theme: LoadedTheme?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let palette = theme.map {
            ThemePalette($0, reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased)
        }
        content
            .tint(palette?.accent)
            .environment(\.themePalette, palette)
            .background {
                if let theme, let palette {
                    GeometryReader { proxy in
                        let frame = theme.artworkFrame(in: proxy.size)
                        if palette.opacity < 1 {
                            Image(decorative: theme.image, scale: 1)
                                .resizable()
                                .frame(width: frame.width, height: frame.height)
                                .position(x: frame.midX, y: frame.midY)
                        }
                        palette.surface.opacity(palette.opacity)
                    }
                    .clipped()
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
    }
}

extension View {
    func leverageTheme(_ theme: LoadedTheme?) -> some View {
        modifier(ThemePresentation(theme: theme))
    }
}
