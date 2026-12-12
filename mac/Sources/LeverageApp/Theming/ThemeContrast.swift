import Foundation

extension ThemeManifest {
    /// Check the worst crop. For white-on-dark type, white art behind
    /// the glass is the brightest possible background, and vice versa.
    func readable(opacity: Double) -> Bool {
        guard let surface = RGB(surface) else { return false }
        let backdrop: Double = base == "dark" ? 1 : 0
        let background = surface.luminance(opacity: opacity, over: backdrop)
        return [text, secondary, accent].allSatisfy { hex in
            guard let color = RGB(hex) else { return false }
            let foreground = color.luminance()
            return base == "dark"
                ? (foreground + 0.05) / (background + 0.05) >= 4.5
                : (background + 0.05) / (foreground + 0.05) >= 4.5
        }
    }

    var lightAccentText: Bool {
        guard let color = RGB(accent) else { return false }
        let value = color.luminance() + 0.05
        return 1.05 / value >= value / 0.05
    }

    private struct RGB {
        let value: UInt32

        init?(_ hex: String) {
            guard hex.utf8.count == 6, hex.allSatisfy(\.isHexDigit),
                  let value = UInt32(hex, radix: 16) else { return nil }
            self.value = value
        }

        func luminance(opacity: Double = 1, over background: Double = 0) -> Double {
            func linear(_ shift: Int) -> Double {
                let channel = Double((value >> shift) & 255) / 255
                let sRGB = channel * opacity + background * (1 - opacity)
                return sRGB <= 0.04045 ? sRGB / 12.92 : pow((sRGB + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
        }
    }
}
