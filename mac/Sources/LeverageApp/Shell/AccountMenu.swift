import AppKit
import SwiftUI

struct AccountMenu: View {
    let context: ScreenContext
    let settingsAreOpen: Bool
    let signOut: @MainActor () async -> Void

    @Environment(\.openSettings) private var openSettings
    @State private var anchor = AccountMenuAnchor()

    var body: some View {
        Button(action: showMenu) {
            HStack(spacing: 8) {
                avatar
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: context.ownerEmail ?? ShellCopy.account.text)
                        .font(.system(size: Tokens.FontSize.body, weight: .semibold))
                        .lineLimit(1)
                    secondLine
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: Tokens.FontSize.small))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 44)
            .foregroundStyle(isSelected ? Tokens.Palette.tabOnForeground : Tokens.Palette.tabForeground)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: Tokens.Radius.control)
                        .fill(Tokens.Palette.tabOnBackground)
                        .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background { AccountMenuAttachment(anchor: anchor).accessibilityHidden(true) }
        .onKeyPress(keys: [.return, .space], phases: .down) { _ in
            showMenu()
            return .handled
        }
        .accessibilityLabel(ShellCopy.accountMenu.text)
        .accessibilityValue(
            Text(verbatim: Self.accessibilityValue(email: context.ownerEmail, line: context.subscription.rowLine.text)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onChange(of: context.ownerEmail) { _, email in
            anchor.updateTitle(email ?? ShellCopy.account.text)
        }
        .onChange(of: context.subscription.menuLine) { _, line in
            anchor.updatePlanLine(line)
        }
    }

    /// The plan's name, "No subscription", or "Card declined" in the stop
    /// colour when a payment has failed (FR-001).
    private var secondLine: some View {
        let line = context.subscription.rowLine
        return HStack(spacing: 4) {
            if line.isProblem {
                Circle()
                    .fill(Tokens.Tone.stop.foreground)
                    .frame(width: 6, height: 6)
            }
            Text(verbatim: line.text)
                .font(.system(size: Tokens.FontSize.small, weight: line.isProblem ? .semibold : .regular))
                .foregroundStyle(line.isProblem ? Tokens.Tone.stop.foreground : Tokens.Palette.text2)
                .lineLimit(1)
        }
    }

    /// What VoiceOver reads after the row's label: the email and the second
    /// line (FR-003).
    static func accessibilityValue(email: String?, line: String) -> String {
        [email, line].compactMap { $0 }.joined(separator: ", ")
    }

    private var avatar: some View {
        ZStack {
            Circle().fill(Tokens.Tone.info.background)
            if let first = context.ownerEmail?.first {
                Text(verbatim: String(first).uppercased())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            } else {
                Image(systemName: "person")
            }
        }
        .font(.system(size: Tokens.FontSize.small, weight: .bold))
        .foregroundStyle(Tokens.Tone.info.foreground)
        .frame(width: 24, height: 24)
    }

    /// What choosing Subscription does: the Subscription page opens (FR-002). The menu and its test both run this.
    static func openSubscription(on navigator: Navigator) {
        navigator.show(.subscription)
    }

    private func showMenu() {
        if context.ownerEmail == nil {
            Task { await context.loadOwnerIdentity() }
        }
        Self.perform(
            anchor.showMenu(
                title: context.ownerEmail ?? ShellCopy.account.text, planLine: context.subscription.menuLine),
            openSubscription: { [navigator = context.navigator] in Self.openSubscription(on: navigator) },
            openSettings: { openSettings() }, signOut: signOut)
    }

    /// The row is drawn as selected, as a tab is, while the Subscription page
    /// or Settings is open (FR-002).
    private var isSelected: Bool {
        settingsAreOpen || context.navigator.place == .subscription
    }

    /// Runs what the owner chose: Subscription opens the Subscription page,
    /// Settings opens Settings, Sign out does what the app menu's Sign out
    /// does (FR-004). Returns the sign-out's task, if one started.
    @discardableResult
    static func perform(
        _ choice: AccountMenuAnchor.Choice?, openSubscription: () -> Void = {}, openSettings: () -> Void,
        signOut: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never>? {
        switch choice {
        case .subscription:
            openSubscription()
            return nil
        case .settings:
            openSettings()
            return nil
        case .signOut:
            return Task { await signOut() }
        case nil:
            return nil
        }
    }
}

// An inert AppKit view pins the system menu above the SwiftUI button.
// AppKit handles menu tracking, including arrows, Return and cancellation.
private struct AccountMenuAttachment: NSViewRepresentable {
    let anchor: AccountMenuAnchor

    func makeNSView(context: Context) -> AccountMenuAnchor { anchor }

    func updateNSView(_ view: AccountMenuAnchor, context: Context) {}
}

final class AccountMenuAnchor: NSView {
    enum Choice { case subscription, settings, signOut }

    /// The item the owner chose in the menu last shown.
    private(set) var choice: Choice?
    private weak var header: NSMenuItem?
    private weak var planItem: NSMenuItem?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func showMenu(title: String, planLine: String) -> Choice? {
        guard window != nil else { return nil }
        let menu = makeMenu(title: title, planLine: planLine)
        defer {
            header = nil
            planItem = nil
        }
        let top = NSPoint(x: bounds.minX, y: bounds.maxY + menu.size.height)
        _ = menu.popUp(positioning: nil, at: top, in: self)
        return choice
    }

    /// The menu: a header of the email and the plan with its price, then
    /// Subscription, Settings ⌘ , and Sign out (FR-002).
    /// A choice is recorded in `choice`.
    func makeMenu(title: String, planLine: String) -> NSMenu {
        choice = nil
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.minimumWidth = bounds.width
        let heading = NSMenuItem.sectionHeader(title: title)
        header = heading
        menu.addItem(heading)
        let plan = NSMenuItem(title: planLine, action: nil, keyEquivalent: "")
        plan.isEnabled = false
        planItem = plan
        menu.addItem(plan)

        let subscription = NSMenuItem(
            title: ShellCopy.subscription.text, action: #selector(chooseSubscription), keyEquivalent: "")
        subscription.image = NSImage(systemSymbolName: "creditcard", accessibilityDescription: nil)
        subscription.target = self
        menu.addItem(subscription)

        let settings = NSMenuItem(title: ShellCopy.settings.text, action: #selector(chooseSettings), keyEquivalent: ",")
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        settings.target = self
        menu.addItem(settings)

        menu.addItem(.separator())
        let signOut = NSMenuItem(title: ShellCopy.signOut.text, action: #selector(chooseSignOut), keyEquivalent: "")
        signOut.image = NSImage(systemSymbolName: "rectangle.portrait.and.arrow.right", accessibilityDescription: nil)
        signOut.target = self
        menu.addItem(signOut)
        return menu
    }

    func updateTitle(_ title: String) {
        header?.title = title
    }

    func updatePlanLine(_ line: String) {
        planItem?.title = line
    }

    @objc private func chooseSubscription() { choice = .subscription }
    @objc private func chooseSettings() { choice = .settings }
    @objc private func chooseSignOut() { choice = .signOut }
}
