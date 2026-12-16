import MacInteractionKit
import SwiftUI

/// The strip above the content: the tab's title, Back to the board on a
/// task's page, and the Add task button on every tab.
struct Toolbar: View {
    let context: ScreenContext
    @Environment(\.themePalette) private var palette

    var body: some View {
        HStack(spacing: 12) {
            if context.navigator.openTaskID != nil {
                Button {
                    context.navigator.closeTask()
                } label: {
                    Label(ShellCopy.backToBoard.text, systemImage: "chevron.left")
                }
                .buttonStyle(.link)
                .font(.system(size: Tokens.FontSize.body, weight: .semibold))
            }
            Text(verbatim: Self.titleText(place: context.navigator.place, savedViewName: context.activeSavedView?.view.name))
                .font(palette?.titleFont ?? .system(size: Tokens.FontSize.head, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
            if let sharing = context.interactions, sharing.enabled {
                let active = context.navigator.place.allowsInteractionSharing
                Button {
                    sharing.setEnabled(false)
                } label: {
                    Label(active ? AccountSettingsCopy.sharing.text : AccountSettingsCopy.paused.text,
                          systemImage: active ? "record.circle" : "pause.circle")
                }
                .help(AccountSettingsCopy.stopSharing.text)
                .accessibilityHint(AccountSettingsCopy.stopSharing.text)
            }
            Button(ShellCopy.addTask.text) {
                context.navigator.presentAddTask()
            }
            .buttonStyle(PrimaryButtonStyle())
            .interactionID("task.add")
            .spotlightAnchor(.addTask)
        }
        .frame(minHeight: 52)
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.bottom, 4)
    }

    /// The title shown above the content: the active saved view's name on the
    /// board, otherwise the tab's name.
    static func titleText(place: Navigator.Place, savedViewName: String?) -> String {
        place == .board ? (savedViewName ?? title(for: place).text) : title(for: place).text
    }

    private static func title(for place: Navigator.Place) -> ShellCopy {
        switch place {
        case .board: ShellCopy.tabBoard
        case .needsYou: ShellCopy.tabNeedsYou
        case .chat: ShellCopy.tabChat
        case .decided: ShellCopy.tabDecided
        case .activity: ShellCopy.tabActivity
        case .agents: ShellCopy.tabAgents
        case .credentials: ShellCopy.tabCredentials
        case .handoff: ShellCopy.tabHandoff
        case .imaginarium: ShellCopy.tabImaginarium
        case .rules: ShellCopy.tabRules
        case .projects: ShellCopy.projects
        case .subscription: ShellCopy.subscription
        }
    }
}

/// The one raised blue button of a screen.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: Tokens.FontSize.body, weight: .semibold))
            .padding(.horizontal, 16)
            .frame(minHeight: 36)
            .foregroundStyle(Tokens.Palette.primaryForeground)
            .background(
                Tokens.Palette.primary.opacity(configuration.isPressed ? 0.85 : 1),
                in: RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous)
            )
            .shadow(color: Tokens.Palette.primary.opacity(0.32), radius: 8, y: 4)
            .opacity(isEnabled ? 1 : 0.38)
    }
}
