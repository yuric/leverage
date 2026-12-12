import AppKit
import LeverageKit
import SwiftUI

/// A globe either fits every enabled seat beside the live cards or gives
/// the whole width back to the floor. Reserve space for keyboard focus too.
struct AgentGlobeLayout {
    struct Marker: Identifiable {
        let view: AgentFloorCardPresentation
        let status: String
        let frame: CGRect

        /// The floor's primary state can outrank a lost connection or a
        /// pending restart. Keep normal connection details in VoiceOver.
        static func status(for view: AgentFloorCardPresentation) -> String {
            let state = view.statusLabel
            let connection = view.rosterRow.connectionLine
            if connection == state + "." || connection == AgentsCopy.chipRunning.text
                || connection == AgentsCopy.stateConnectsOnItsOwn.text
                || (view.card.state == .stopped && connection == AgentsCopy.chipNotRunning.text) {
                return state
            }
            // Keep the two restart sentences on separate, short lines.
            return state + "\n" + connection.replacingOccurrences(of: ". ", with: ".\n")
        }

        var id: UUID { view.card.id }
        @MainActor static let nameFont = NSFont.systemFont(ofSize: Tokens.FontSize.body, weight: .semibold)
        @MainActor static let stateFont = NSFont.systemFont(ofSize: Tokens.FontSize.small)
    }

    let width: CGFloat
    let diameter: CGFloat
    let markers: [Marker]

    @MainActor init?(floor: AgentFloor, available: CGSize) {
        // The floor's HStack offers each side half the space after its
        // 12pt gutter. A wider fixed frame would spill into the rail.
        width = min((available.width - 12) / 2, available.width - 320, available.height * 1.35)
        diameter = min(width, available.height) * 0.94
        let count = floor.cards.count
        guard count > 0, diameter >= 240 else { return nil }
        let bounds = CGRect(origin: .zero, size: CGSize(width: width, height: available.height))
        let rows = CGFloat((count + 1) / 2)
        let span = diameter * 0.68
        guard (rows - 1) * 56 <= span else { return nil }

        // Stable positions through changes in the server's state ordering.
        let ids = floor.cards.map(\.id).sorted()
        var result: [Marker] = []
        for card in floor.cards {
            let view = AgentFloorCardPresentation(card: card, asOf: floor.asOf)
            guard let index = ids.firstIndex(of: card.id),
                  card.seat.name.rangeOfCharacter(from: .newlines) == nil else { return nil }
            let name = (card.seat.name as NSString).size(withAttributes: [.font: Marker.nameFont])
            let status = Marker.status(for: view)
            let state = (status as NSString).size(withAttributes: [.font: Marker.stateFont])
            let w = ceil(max(name.width, state.width)) + 56
            let h = max(44, ceil(name.height + state.height) + 12)
            let side: CGFloat = index.isMultiple(of: 2) ? -1 : 1
            let offset = min(width * 0.24, diameter * 0.29, max(0, (width - w) / 2 - 6))
            let x = bounds.midX + (count == 1 ? 0 : side * offset)
            let y = bounds.midY + (count == 1 ? 0 : span * (CGFloat(index) / CGFloat(count - 1) - 0.5))
            let frame = CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h)
            let padded = frame.insetBy(dx: -6, dy: -6)
            guard bounds.contains(padded), !result.contains(where: { padded.intersects($0.frame) }) else { return nil }
            result.append(Marker(view: view, status: status, frame: frame))
        }
        markers = result
    }
}

/// The floor owns selection and scrolling. No second timer or connection model.
struct AgentGlobe: View {
    let layout: AgentGlobeLayout
    let selected: UUID?
    let select: (UUID) -> Void

    var body: some View {
        ZStack {
            sphere
                .frame(width: layout.diameter, height: layout.diameter)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            ForEach(layout.markers) { marker in
                button(marker)
                    .position(x: marker.frame.midX, y: marker.frame.midY)
            }
        }
        .frame(width: layout.width)
        .frame(maxHeight: .infinity)
        .background {
            RadialGradient(colors: [Tokens.Palette.flatSurface, .clear], center: .center,
                           startRadius: layout.diameter * 0.15, endRadius: layout.diameter / 2)
                .allowsHitTesting(false)
        }
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AgentsCopy.agentGlobe.text)
    }

    private func button(_ marker: AgentGlobeLayout.Marker) -> some View {
        let view = marker.view
        let row = view.rosterRow
        let active = marker.id == selected
        let state = view.statusLabel + "."
        let description = state == row.connectionLine ? state : state + " " + row.connectionLine
        let shape = RoundedRectangle(cornerRadius: 22, style: .circular)
        let tint = Tokens.ProviderMark.tint(for: view.providerGroup).foreground
        return Button { select(marker.id) } label: {
            HStack(spacing: 8) {
                ZStack {
                    if active {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(Tokens.Palette.primaryForeground, Tokens.Palette.primary)
                    } else {
                        Circle()
                            .fill(RadialGradient(colors: [.white, tint, Tokens.Palette.primary],
                                                 center: .topLeading, startRadius: 1, endRadius: 22))
                            .shadow(color: tint.opacity(0.55), radius: 5)
                    }
                }
                .frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: row.name)
                        .font(Font(AgentGlobeLayout.Marker.nameFont))
                        .foregroundStyle(Tokens.Palette.text)
                    Text(verbatim: marker.status)
                        .font(Font(AgentGlobeLayout.Marker.stateFont))
                        .foregroundStyle(Tokens.Palette.text2)
                }
                .fixedSize()
            }
            .frame(width: marker.frame.width, height: marker.frame.height)
            .background(Tokens.Palette.flatSurface, in: shape)
            .overlay(shape.strokeBorder(
                active ? Tokens.Palette.primary : Tokens.Palette.text2.opacity(0.72), lineWidth: active ? 2 : 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(AgentsCopy.showAgentCard.filled(["agent": row.name]))
        .accessibilityLabel(Text(verbatim: row.name))
        .accessibilityValue(Text(verbatim: description))
        .accessibilityHint(AgentsCopy.showAgentCard.filled(["agent": row.name]))
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    /// Still, even with Reduce Motion off. The theme supplies the light and
    /// the underlying artwork. No map or implied geographical positions.
    private var sphere: some View {
        let tint = Tokens.Palette.primary
        let light = Tokens.Palette.text
        let rim = AngularGradient(
            colors: [tint, tint.opacity(0.2), light, tint, .clear, tint, light, tint], center: .center)
        return ZStack {
            Circle()
                .fill(RadialGradient(
                    stops: [.init(color: tint.opacity(0.05), location: 0),
                            .init(color: tint.opacity(0.16), location: 0.75),
                            .init(color: tint.opacity(0.4), location: 1)],
                    center: .center, startRadius: 0, endRadius: layout.diameter / 2))
            ForEach([-32, 9, 58], id: \.self) { angle in
                Ellipse()
                    .stroke(rim, lineWidth: 1)
                    .frame(height: layout.diameter * 0.56)
                    .rotationEffect(.degrees(Double(angle)))
                    .opacity(0.48)
            }
            Circle().stroke(rim, lineWidth: 1.5)
                .shadow(color: tint, radius: 6)
        }
    }
}
