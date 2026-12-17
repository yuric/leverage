import MacInteractionKit
import SwiftUI

/// Extra shortcuts. The sidebar still owns the account, status and update controls.
struct FloatingNavigation: View {
    let context: ScreenContext
    let style: ThemeLayout.Navigation
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.themePalette) private var palette

    static var primary: [SidePane.Tab] {
        [Navigator.Place.board, .agents, .chat, .needsYou].compactMap { place in
            SidePane.tabs.first { $0.place == place }
        }
    }

    static func fits(_ style: ThemeLayout.Navigation, in size: CGSize) -> Bool {
        // Reserve space outside the screen instead of drawing over its controls.
        switch style {
        case .bar: size.width >= Tokens.minimumWindowWidth && size.height >= Tokens.minimumWindowHeight + 64
        case .rail: size.width >= Tokens.minimumWindowWidth + 68 && size.height >= Tokens.minimumWindowHeight
        }
    }

    var body: some View {
        let rail = style == .rail
        let layout = rail ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        let primary = Self.primary
        layout {
            ForEach(primary, id: \.place) { tab in
                let selected = context.navigator.place == tab.place
                Button {
                    context.navigator.shortcut(tab.place)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.symbol)
                            .symbolVariant(selected ? .fill : .none)
                            .frame(width: 18)
                        if !rail { Text(tab.copy.text) }
                    }
                    .font(.system(size: rail ? 15 : 13, weight: .semibold))
                    .padding(.horizontal, rail ? 0 : 11)
                    .frame(width: rail ? 36 : nil, height: 36)
                    .foregroundStyle(selected ? Tokens.Palette.primaryForeground : Tokens.Palette.text)
                    .background {
                        if selected {
                            Capsule().fill(Tokens.Palette.primary)
                                .shadow(color: .black.opacity(0.20), radius: 4, y: 2)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .interactionID(option: tab.place)
                .help(tab.copy.text)
                .accessibilityLabel(tab.copy.text)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Menu {
                ForEach(SidePane.tabs.filter { !primary.contains($0) }, id: \.place) { tab in
                    Button(tab.copy.text, systemImage: tab.symbol) { context.navigator.shortcut(tab.place) }
                }
                Button(ShellCopy.projects.text, systemImage: "folder") { context.navigator.shortcut(.projects) }
                Button(ShellCopy.subscription.text, systemImage: "creditcard") { context.navigator.shortcut(.subscription) }
            } label: {
                Image(systemName: "ellipsis").frame(width: 36, height: 36)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(ShellCopy.moreDestinations.text)
            .accessibilityLabel(ShellCopy.moreDestinations.text)
        }
        .fixedSize()
        .padding(6)
        .background {
            if !solid && contrast != .increased {
                Capsule().fill(.ultraThinMaterial)
            }
            Capsule().fill(palette?.surface.opacity(palette?.opacity ?? 1) ?? .clear)
        }
        .overlay(Capsule().strokeBorder(Tokens.Palette.rim))
        .shadow(color: .black.opacity(0.17), radius: 10, y: 4)
        .padding(8)
    }
}

/// Record only the live viewport, scoped to this window. The returning screen
/// can be a task page or the board, which scrolls on both axes.
struct ShortcutViewport: NSViewRepresentable {
    @Environment(ScreenContext.self) private var context: ScreenContext?

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.navigator = self.context?.navigator
        view.connect()
    }

    final class Probe: NSView {
        weak var navigator: Navigator?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            connect()
        }

        func connect() {
            guard window != nil, let scroll = enclosingScrollView, let navigator,
                  navigator.place == .board else { return }
            navigator.boardViewport = scroll.contentView
            guard let origin = navigator.returnOrigin else { return }
            Task { @MainActor [weak scroll, weak navigator] in
                guard let scroll, let navigator, navigator.place == .board,
                      navigator.boardViewport === scroll.contentView, navigator.returnOrigin == origin else { return }
                navigator.returnOrigin = nil
                scroll.layoutSubtreeIfNeeded()
                scroll.contentView.scroll(to: origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
    }
}
