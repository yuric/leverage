import AppKit
import Carbon.HIToolbox
import SwiftUI

/// An in-window sheet. Mounting the editor does not wait for a search or for
/// the selected row's data.
struct CommandMenuHost<Content: View>: View {
    let context: ScreenContext
    @ViewBuilder let content: () -> Content
    @Environment(\.themeLayout) private var layout
    @State private var menu: CommandMenuModel?
    @State private var editor = CommandMenuEditor()
    @State private var windowAllowsShortcuts = false

    private var query: Binding<String> {
        Binding(get: { menu?.query ?? "" }, set: { menu?.query = $0 })
    }

    var body: some View {
        content()
            .allowsHitTesting(menu == nil)
            .accessibilityHidden(menu != nil)
            .overlay(alignment: .top) {
                if menu != nil {
                    Rectangle()
                        .fill(Tokens.Palette.scrim)
                        .ignoresSafeArea()
                        .onTapGesture { closeMenu() }
                        .accessibilityHidden(true)
                }
                CommandMenuView(model: menu, query: query, editor: editor, dismiss: closeMenu, perform: perform)
                    .padding(.top, 46)
                    .opacity(menu == nil ? 0 : 1)
                    .allowsHitTesting(menu != nil)
                    .accessibilityHidden(menu == nil)
            }
            .backgroundPreferenceValue(DisplayedInboxRow.self) { displayedRow in
                MainWindowKeyboard(
                    handle: { event, window in handle(event, window, displayedRow: displayedRow) },
                    availabilityChanged: { windowAllowsShortcuts = $0 })
                    .frame(width: 0, height: 0)
            }
            .focusedSceneValue(\.openCommandMenu, availableMenuAction)
            // The menu is a sheet in the window: the setup spotlight steps aside (OB-34).
            .setupSheetOpen(menu != nil)
    }

    private var availableMenuAction: (() -> Void)? {
        guard windowAllowsShortcuts, !context.navigator.isAddTaskPresented else { return nil }
        return { openMenu() }
    }

    private func openMenu() {
        guard menu == nil, !context.navigator.isAddTaskPresented,
              let window = editor.field?.window, MainWindowShortcut.isAvailable(in: window) else { return }
        menu = CommandMenuModel(context: context)
        editor.focus()
    }

    private func closeMenu() {
        menu = nil
        editor.restoreFocus()
    }

    private func perform(_ entry: CommandMenuEntry) {
        guard let opened = menu else { return }
        closeMenu()
        let usingShortcuts = layout.navigation != nil
        Task { await opened.perform(entry, usingShortcuts: usingShortcuts) }
    }

    private func handle(_ event: NSEvent, _ window: NSWindow, displayedRow: NeedsYouRow?) -> Bool {
        guard !context.navigator.isAddTaskPresented else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers == .command, let key = event.charactersIgnoringModifiers?.lowercased(),
           let shortcut = MainWindowShortcut(rawValue: key) {
            if !event.isARepeat {
                switch shortcut {
                case .menu, .find: openMenu()
                case .addTask:
                    closeMenu()
                    context.navigator.presentAddTask()
                }
            }
            return true
        }
        let code = Int(event.keyCode)
        if let menu {
            if modifiers.isEmpty, code == kVK_Escape, !editor.isComposing {
                closeMenu()
                return true
            }
            guard editor.keepFocus() else { return true }
            if code == kVK_Tab, modifiers.isEmpty || modifiers == .shift {
                if !editor.isComposing { menu.moveSelection(by: modifiers == .shift ? -1 : 1) }
                return true
            }
            guard modifiers.isEmpty else { return false }
            // Give input methods their own Escape, Return and arrows while
            // the owner is composing a character.
            if editor.isComposing { return false }
            switch code {
            case kVK_UpArrow: menu.moveSelection(by: -1)
            case kVK_DownArrow: menu.moveSelection(by: 1)
            case kVK_Return, kVK_ANSI_KeypadEnter:
                if !event.isARepeat, let entry = menu.selectedEntry { perform(entry) }
            default: return false
            }
            return true
        }
        guard modifiers.isEmpty, !(window.firstResponder is NSText), !(window.firstResponder is NSTextField),
              context.setup.presentation != .assistant else { return false }
        if let text = event.charactersIgnoringModifiers, text.count == 1, let number = Int(text),
           !event.isARepeat, context.pickInboxNumber(number, displayed: displayedRow) { return true }
        return context.navigateRows(keyCode: code)
    }
}

private struct OpenCommandMenuKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var openCommandMenu: (() -> Void)? {
        get { self[OpenCommandMenuKey.self] }
        set { self[OpenCommandMenuKey.self] = newValue }
    }
}

struct CommandMenuCommands: Commands {
    @FocusedValue(\.openCommandMenu) private var open

    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Button(CommandMenuCopy.menu.text) { open?() }
                .keyboardShortcut(MainWindowShortcut.menu.key)
                .disabled(open == nil)
            Button(CommandMenuCopy.searchWorkspace.text) { open?() }
                .keyboardShortcut(MainWindowShortcut.find.key)
                .disabled(open == nil)
        }
    }
}
