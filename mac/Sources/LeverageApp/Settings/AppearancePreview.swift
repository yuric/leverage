import SwiftUI

/// Only visible tiles request a preview. Artwork never supplies controls or
/// accessibility elements, even in this miniature of the standard layout.
struct AppearancePreview: View {
    let choice: AppearanceChoice
    let scan: Int
    let problem: (URL, String?) -> Void
    @State private var image: CGImage?

    var body: some View {
        GeometryReader { geometry in
            if choice.standard == .system {
                window(dark: false)
                    .overlay {
                        window(dark: true)
                            .mask(alignment: .trailing) {
                                Rectangle().frame(width: geometry.size.width / 2)
                            }
                    }
            } else {
                window(dark: choice.standard == .dark || choice.theme?.manifest?.base == "dark")
            }
        }
        .frame(height: 68)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: scan) {
            guard let entry = choice.theme else { return }
            image = nil
            guard entry.problem == nil else { return }
            do {
                let preview = try await ThemeLoader.preview(entry)
                guard !Task.isCancelled else { return }
                image = preview
                problem(entry.id, nil)
            } catch {
                if !Task.isCancelled { problem(entry.id, error.localizedDescription) }
            }
        }
        .onDisappear { image = nil }
    }

    private func window(dark: Bool) -> some View {
        let backing = dark ? Color(red: 0.07, green: 0.09, blue: 0.15) : Color(red: 0.86, green: 0.89, blue: 0.96)
        let ink = dark ? Color.white : Color.black
        let panel = image == nil ? (dark ? Color.white.opacity(0.13) : Color.white)
            : (dark ? Color.black.opacity(0.36) : Color.white.opacity(0.60))

        return HStack(spacing: 5) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 2) {
                    ForEach(0..<3) { _ in Circle().fill(ink.opacity(0.45)).frame(width: 3, height: 3) }
                }
                ForEach(0..<4) { index in
                    Capsule().fill(ink.opacity(index == 0 ? 0.28 : 0.14)).frame(height: 3)
                }
                Spacer(minLength: 0)
                Capsule().fill(ink.opacity(0.20)).frame(height: 3)
            }
            .padding(4)
            .frame(width: 26)
            .background(panel, in: RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 5) {
                Capsule().fill(ink.opacity(0.35)).frame(width: 30, height: 4)
                HStack(spacing: 3) {
                    ForEach(0..<3) { index in
                        VStack(spacing: 3) {
                            RoundedRectangle(cornerRadius: 2).fill(panel).frame(height: 12)
                            if index != 1 { RoundedRectangle(cornerRadius: 2).fill(panel).frame(height: 9) }
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            .padding(.top, 3)
        }
        .padding(5)
        .background {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                backing
            }
        }
    }
}
