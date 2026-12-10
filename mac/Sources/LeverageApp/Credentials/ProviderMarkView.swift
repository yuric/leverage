import LeverageKit
import SwiftUI

/// Official provider icon inside a tinted rounded badge (26×26 regular, 22×22 compact).
struct ProviderMarkView: View {
    enum Size: Sendable {
        case regular
        case compact

        var badgeSize: CGFloat { self == .regular ? 26 : 22 }
        var badgeRadius: CGFloat { self == .regular ? 7 : 6 }
        var iconSize: CGFloat { self == .regular ? 15 : 12 }
        var fallbackIconSize: CGFloat { self == .regular ? 12 : 10 }
    }

    let group: ProviderGroup
    var size: Size = .regular

    var body: some View {
        let tint = Tokens.ProviderMark.tint(for: group)
        let layers = ProviderMarkVector.paths(for: group, size: size.iconSize)
        ZStack {
            if layers.isEmpty {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: size.fallbackIconSize, weight: .semibold))
                    .foregroundStyle(tint.foreground)
            } else {
                Canvas { context, _ in
                    for layer in layers {
                        switch layer.style {
                        case .fill(let evenOdd):
                            context.fill(
                                layer.path, with: .color(tint.foreground),
                                style: FillStyle(eoFill: evenOdd))
                        case .stroke(let lineWidth):
                            context.stroke(
                                layer.path, with: .color(tint.foreground),
                                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
                        }
                    }
                }
                .frame(width: size.iconSize, height: size.iconSize)
            }
        }
        .frame(width: size.badgeSize, height: size.badgeSize)
        .background(tint.background, in: RoundedRectangle(cornerRadius: size.badgeRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: size.badgeRadius, style: .continuous)
                .strokeBorder(Tokens.Palette.lineSoft, lineWidth: 1))
        .accessibilityHidden(true)
    }
}

/// Vector paths in a `size × size` coordinate box scaled from the 24×24 SVG marks.
enum ProviderMarkVector {
    enum DrawStyle: Equatable {
        case fill(evenOdd: Bool)
        case stroke(lineWidth: CGFloat)
    }

    struct Layer {
        let path: Path
        let style: DrawStyle
    }

    static func paths(for group: ProviderGroup, size: CGFloat) -> [Layer] {
        let scale = size / 24
        switch group {
        case .anthropic:
            return [Layer(path: claudePath().scaled(by: scale), style: .stroke(lineWidth: 2.1 * scale))]
        case .openai:
            return [Layer(path: codexPath().scaled(by: scale), style: .fill(evenOdd: true))]
        case .google:
            return [Layer(path: geminiPath().scaled(by: scale), style: .fill(evenOdd: false))]
        case .xai:
            return grokPaths().map { Layer(path: $0.scaled(by: scale), style: .fill(evenOdd: false)) }
        default: // .openrouter and any future ProviderGroup use SF Symbol fallback
            return []
        }
    }

    private static func claudePath() -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 12, y: 3))
        path.addLine(to: CGPoint(x: 12, y: 21))
        path.move(to: CGPoint(x: 4.2, y: 7.5))
        path.addLine(to: CGPoint(x: 19.8, y: 16.5))
        path.move(to: CGPoint(x: 19.8, y: 7.5))
        path.addLine(to: CGPoint(x: 4.2, y: 16.5))
        return path
    }

    private static func codexPath() -> Path {
        var path = Path()
        // Outer 6-lobed bloom
        let bloomPoints: [CGPoint] = [
            CGPoint(x: 20.33, y: 13.47),
            CGPoint(x: 14.89, y: 19.94),
            CGPoint(x: 6.57, y: 18.48),
            CGPoint(x: 3.67, y: 10.53),
            CGPoint(x: 9.11, y: 4.06),
            CGPoint(x: 17.43, y: 5.52),
        ]
        path.move(to: CGPoint(x: 17.43, y: 5.52))
        for point in bloomPoints {
            path.addSVGArc(radius: 5, largeArc: false, sweep: true, to: point)
        }
        path.closeSubpath()

        // Inner `>` prompt cutout (even-odd)
        path.move(to: CGPoint(x: 7.5, y: 8.15))
        path.addSVGArc(radius: 1.1, largeArc: false, sweep: true, to: CGPoint(x: 9.06, y: 8.15))
        path.addLine(to: CGPoint(x: 12.11, y: 11.22))
        path.addSVGArc(radius: 1.1, largeArc: false, sweep: true, to: CGPoint(x: 12.11, y: 12.78))
        path.addLine(to: CGPoint(x: 9.06, y: 15.85))
        path.addSVGArc(radius: 1.1, largeArc: true, sweep: true, to: CGPoint(x: 7.5, y: 14.29))
        path.addLine(to: CGPoint(x: 9.78, y: 12))
        path.addLine(to: CGPoint(x: 7.5, y: 9.71))
        path.addSVGArc(radius: 1.1, largeArc: false, sweep: true, to: CGPoint(x: 7.5, y: 8.15))
        path.closeSubpath()

        // Inner `_` prompt cutout (even-odd)
        path.move(to: CGPoint(x: 12.05, y: 14.05))
        path.addSVGArc(radius: 1.1, largeArc: false, sweep: true, to: CGPoint(x: 13.15, y: 12.95))
        path.addLine(to: CGPoint(x: 16.65, y: 12.95))
        path.addSVGArc(radius: 1.1, largeArc: true, sweep: true, to: CGPoint(x: 16.65, y: 15.15))
        path.addLine(to: CGPoint(x: 13.15, y: 15.15))
        path.addSVGArc(radius: 1.1, largeArc: false, sweep: true, to: CGPoint(x: 12.05, y: 14.05))
        path.closeSubpath()
        return path
    }

    private static func geminiPath() -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 12, y: 2.5))
        path.addCurve(to: CGPoint(x: 21.5, y: 12), control1: CGPoint(x: 12.45, y: 7.35), control2: CGPoint(x: 16.65, y: 11.55))
        path.addCurve(to: CGPoint(x: 12, y: 21.5), control1: CGPoint(x: 16.65, y: 12.45), control2: CGPoint(x: 12.45, y: 16.65))
        path.addCurve(to: CGPoint(x: 2.5, y: 12), control1: CGPoint(x: 11.55, y: 16.65), control2: CGPoint(x: 7.35, y: 12.45))
        path.addCurve(to: CGPoint(x: 12, y: 2.5), control1: CGPoint(x: 7.35, y: 11.55), control2: CGPoint(x: 11.55, y: 7.35))
        path.closeSubpath()
        return path
    }

    private static func grokPaths() -> [Path] {
        var slash = Path()
        slash.move(to: CGPoint(x: 9.3, y: 15.65))
        slash.addLine(to: CGPoint(x: 20.7, y: 2.7))
        slash.addCurve(to: CGPoint(x: 21.4, y: 3.08), control1: CGPoint(x: 20.98, y: 2.38), control2: CGPoint(x: 21.5, y: 2.66))
        slash.addCurve(to: CGPoint(x: 17.45, y: 10.2), control1: CGPoint(x: 20.72, y: 5.94), control2: CGPoint(x: 19.35, y: 8.28))
        slash.addLine(to: CGPoint(x: 11.7, y: 16.02))
        slash.addCurve(to: CGPoint(x: 9.3, y: 15.65), control1: CGPoint(x: 11.02, y: 16.7), control2: CGPoint(x: 9.85, y: 16.46))
        slash.closeSubpath()

        var lowerArc = Path()
        lowerArc.move(to: CGPoint(x: 19.85, y: 9.15))
        lowerArc.addCurve(to: CGPoint(x: 20.6, y: 12.67), control1: CGPoint(x: 20.33, y: 10.22), control2: CGPoint(x: 20.6, y: 11.41))
        lowerArc.addCurve(to: CGPoint(x: 12.0, y: 21.25), control1: CGPoint(x: 20.6, y: 17.41), control2: CGPoint(x: 16.75, y: 21.25))
        lowerArc.addCurve(to: CGPoint(x: 6.48, y: 19.23), control1: CGPoint(x: 9.9, y: 21.25), control2: CGPoint(x: 7.97, y: 20.49))
        lowerArc.addLine(to: CGPoint(x: 8.54, y: 17.15))
        lowerArc.addCurve(to: CGPoint(x: 12.0, y: 18.37), control1: CGPoint(x: 9.51, y: 17.91), control2: CGPoint(x: 10.72, y: 18.37))
        lowerArc.addCurve(to: CGPoint(x: 17.7, y: 12.67), control1: CGPoint(x: 15.15, y: 18.37), control2: CGPoint(x: 17.7, y: 15.82))
        lowerArc.addCurve(to: CGPoint(x: 17.47, y: 11.07), control1: CGPoint(x: 17.7, y: 12.12), control2: CGPoint(x: 17.62, y: 11.58))
        lowerArc.addLine(to: CGPoint(x: 19.85, y: 9.15))
        lowerArc.closeSubpath()

        var upperArc = Path()
        upperArc.move(to: CGPoint(x: 3.55, y: 20.3))
        upperArc.addCurve(to: CGPoint(x: 2.87, y: 19.78), control1: CGPoint(x: 3.19, y: 20.62), control2: CGPoint(x: 2.67, y: 20.22))
        upperArc.addLine(to: CGPoint(x: 4.49, y: 16.26))
        upperArc.addSVGArc(radius: 8.57, largeArc: false, sweep: true, to: CGPoint(x: 12.0, y: 4.1))
        upperArc.addCurve(to: CGPoint(x: 16.88, y: 5.63), control1: CGPoint(x: 13.82, y: 4.1), control2: CGPoint(x: 15.5, y: 4.66))
        upperArc.addLine(to: CGPoint(x: 14.88, y: 7.78))
        upperArc.addSVGArc(radius: 5.66, largeArc: false, sweep: false, to: CGPoint(x: 12.0, y: 7.0))
        upperArc.addCurve(to: CGPoint(x: 6.3, y: 12.7), control1: CGPoint(x: 8.85, y: 7.0), control2: CGPoint(x: 6.3, y: 9.55))
        upperArc.addCurve(to: CGPoint(x: 7.62, y: 16.34), control1: CGPoint(x: 6.3, y: 14.08), control2: CGPoint(x: 6.8, y: 15.35))
        upperArc.addLine(to: CGPoint(x: 3.55, y: 20.3))
        upperArc.closeSubpath()

        return [slash, lowerArc, upperArc]
    }
}

private extension Path {
    func scaled(by factor: CGFloat) -> Path {
        applying(CGAffineTransform(scaleX: factor, y: factor))
    }

    /// Converts an SVG circular arc command (`A r r 0 largeArc sweep x y`) to cubic Beziers
    /// in SwiftUI's Y-down coordinate system per W3C SVG 1.1 Appendix F.6.5.
    mutating func addSVGArc(radius: Double, largeArc: Bool, sweep: Bool, to end: CGPoint) {
        guard let start = currentPoint, start != end, radius > 0 else {
            addLine(to: end)
            return
        }
        let x1 = Double(start.x), y1 = Double(start.y)
        let x2 = Double(end.x), y2 = Double(end.y)
        let dx2 = (x1 - x2) * 0.5
        let dy2 = (y1 - y2) * 0.5
        var r = abs(radius)
        let d2 = dx2 * dx2 + dy2 * dy2
        if d2 > r * r {
            r = sqrt(d2)
        }
        let num = max(0, r * r - d2)
        let sign = (largeArc == sweep) ? -1.0 : 1.0
        let factor = sign * sqrt(num / max(d2, 1e-12))
        let cxp = factor * dy2
        let cyp = factor * -dx2
        let cx = cxp + (x1 + x2) * 0.5
        let cy = cyp + (y1 + y2) * 0.5

        let ux = (dx2 - cxp) / r
        let uy = (dy2 - cyp) / r
        let vx = (-dx2 - cxp) / r
        let vy = (-dy2 - cyp) / r

        let theta1 = atan2(uy, ux)
        var dTheta = atan2(ux * vy - uy * vx, ux * vx + uy * vy)
        if !sweep && dTheta > 0 { dTheta -= 2 * .pi }
        if sweep && dTheta < 0 { dTheta += 2 * .pi }

        let segments = max(1, Int(ceil(abs(dTheta) / (.pi * 0.5))))
        let step = dTheta / Double(segments)
        for index in 0..<segments {
            let t0 = theta1 + Double(index) * step
            let t1 = t0 + step
            let alpha = (4.0 / 3.0) * tan(step * 0.25)
            let p1 = CGPoint(x: cx + r * cos(t1), y: cy + r * sin(t1))
            let c1 = CGPoint(x: cx + r * (cos(t0) - alpha * sin(t0)), y: cy + r * (sin(t0) + alpha * cos(t0)))
            let c2 = CGPoint(x: cx + r * (cos(t1) + alpha * sin(t1)), y: cy + r * (sin(t1) - alpha * cos(t1)))
            addCurve(to: p1, control1: c1, control2: c2)
        }
    }
}
