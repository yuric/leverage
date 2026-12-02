import LeverageKit
import SwiftUI

extension LabelColour {
    var tint: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .teal: .teal
        case .blue: .blue
        case .purple: .purple
        case .grey: .gray
        }
    }
}

struct LabelPill: View {
    let label: WorkspaceLabel

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(label.colour.tint).frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(verbatim: label.name)
                .lineLimit(1)
        }
        .font(.caption)
        .foregroundStyle(Tokens.Palette.text)
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(Tokens.Palette.inset, in: Capsule())
    }
}
