import LeverageKit
import SwiftUI

struct PriorityBars: View {
    let priority: Priority

    nonisolated static func activeCount(_ priority: Priority) -> Int { priority.barCount }

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<3) { index in
                RoundedRectangle(cornerRadius: 1)
                    .fill(index < Self.activeCount(priority) ? Tokens.Palette.text : Tokens.Palette.line)
                    .frame(width: 3, height: CGFloat(5 + index * 3))
            }
        }
        .frame(height: 14, alignment: .bottom)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(BoardListCopy.priority.text)
        .accessibilityValue(BoardListCopy.priority(priority))
    }
}
