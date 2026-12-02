import AppKit
import SwiftUI

struct CommandMenuView: View {
    let model: CommandMenuModel?
    @Binding var query: String
    let editor: CommandMenuEditor
    let dismiss: () -> Void
    let perform: (CommandMenuEntry) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Tokens.Palette.text2)
                    .accessibilityHidden(true)
                CommandMenuInput(query: $query, editor: editor)
                    .frame(height: 26)
                Button(action: dismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Tokens.Palette.text2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(CommandMenuCopy.close.text)
            }
            .padding(14)
            Divider()
            if let model { results(for: model) }
        }
        .frame(width: 520)
        .background(Tokens.Palette.sheet, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay {
            RoundedRectangle(cornerRadius: Tokens.Radius.card)
                .strokeBorder(Tokens.Palette.line, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.22), radius: 22, y: 9)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(CommandMenuCopy.menu.text)
        .task(id: model?.searchTerm) { await model?.search() }
        .task(id: model.map(ObjectIdentifier.init)) { await model?.readTask() }
    }

    private func results(for model: CommandMenuModel) -> some View {
        let entries = model.entries
        let selected = model.selectedEntry?.id
        var seen = Set<CommandMenuEntry.Group>()
        let groups = entries.map(\.group).filter { seen.insert($0).inserted }
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(groups, id: \.self) { group in
                        let matches = entries.filter { $0.group == group }
                        Text(group.title)
                            .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                            .foregroundStyle(Tokens.Palette.text2)
                            .padding(.horizontal, 8)
                            .padding(.top, 7)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(matches) { entry in
                            row(entry, isSelected: entry.id == selected)
                                .id(entry.id)
                        }
                    }
                    if let error = model.searchFailure {
                        notice(error.text)
                    } else if model.isSearching {
                        notice(CommandMenuCopy.searching.text)
                    } else if entries.isEmpty {
                        notice(CommandMenuCopy.noResults.text)
                    }
                }
                .padding(8)
            }
            .onChange(of: selected) { _, id in
                if let id { reader.scrollTo(id) }
            }
        }
        .frame(height: 354)
    }

    private func notice(_ message: String) -> some View {
        Text(verbatim: message)
            .font(.system(size: Tokens.FontSize.body))
            .foregroundStyle(Tokens.Palette.text2)
            .padding(8)
    }

    private func row(_ entry: CommandMenuEntry, isSelected: Bool) -> some View {
        Button { perform(entry) } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: entry.title)
                        .font(.system(size: Tokens.FontSize.body, weight: isSelected ? .semibold : .regular))
                        .lineLimit(1)
                    if let detail = entry.subtitle {
                        Text(verbatim: detail)
                            .font(.system(size: Tokens.FontSize.small))
                            .foregroundStyle(Tokens.Palette.text2)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if entry.destination == .addTask {
                    shortcut(MainWindowShortcut.addTask.label, accessibility: ShellCopy.addTask.text)
                } else if case .solution(_, let number) = entry.destination {
                    shortcut(String(number), accessibility: entry.title)
                } else if isSelected || entry.group == .action {
                    shortcut("↩", accessibility: CommandMenuCopy.useReturn.text)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(minHeight: 30)
            .background(isSelected ? Tokens.Palette.inset : .clear,
                        in: RoundedRectangle(cornerRadius: Tokens.Radius.control))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func shortcut(_ key: String, accessibility: String) -> some View {
        Text(verbatim: key)
            .font(.system(size: Tokens.FontSize.small, weight: .medium, design: .monospaced))
            .foregroundStyle(Tokens.Palette.text2)
            .accessibilityLabel(accessibility)
    }
}

/// The field lives with the window, so a shortcut can focus it before
/// SwiftUI lays out the results. While closed it stays out of the key loop.
@MainActor
final class CommandMenuEditor {
    weak var field: CommandMenuTextField?

    var isComposing: Bool { (field?.currentEditor() as? NSTextView)?.hasMarkedText() == true }

    func focus() { field?.focusMenu() }
    func restoreFocus() { field?.restoreFocus() }

    func keepFocus() -> Bool {
        guard let field, let window = field.window else { return false }
        if let responder = window.firstResponder, responder === field || responder === field.currentEditor() {
            return true
        }
        guard window.makeFirstResponder(field) else { return false }
        if let input = field.currentEditor() {
            // AppKit selects the entire value when it starts editing again.
            input.selectedRange = NSRange(location: input.string.utf16.count, length: 0)
        }
        return true
    }
}

private struct CommandMenuInput: NSViewRepresentable {
    @Binding var query: String
    let editor: CommandMenuEditor

    func makeCoordinator() -> Coordinator { Coordinator(query: $query) }

    func makeNSView(context: Context) -> CommandMenuTextField {
        let field = CommandMenuTextField()
        field.delegate = context.coordinator
        field.font = .systemFont(ofSize: 15)
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.placeholderString = CommandMenuCopy.searchPlaceholder.text
        field.setAccessibilityLabel(CommandMenuCopy.searchWorkspace.text)
        editor.field = field
        return field
    }

    func updateNSView(_ field: CommandMenuTextField, context: Context) {
        context.coordinator.query = $query
        if field.stringValue != query { field.stringValue = query }
    }

    static func dismantleNSView(_ field: CommandMenuTextField, coordinator: Coordinator) {
        field.restoreFocus()
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var query: Binding<String>

        init(query: Binding<String>) { self.query = query }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            query.wrappedValue = field.stringValue
        }
    }
}

final class CommandMenuTextField: NSTextField {
    private weak var previousFocus: NSResponder?
    private var menuIsOpen = false

    override var acceptsFirstResponder: Bool { menuIsOpen && super.acceptsFirstResponder }

    func focusMenu() {
        guard let window else { return }
        let first = window.firstResponder
        if let fieldEditor = first as? NSTextView, fieldEditor.isFieldEditor {
            previousFocus = fieldEditor.delegate as? NSResponder
        } else {
            previousFocus = first
        }
        menuIsOpen = true
        stringValue = ""
        window.makeFirstResponder(self)
    }

    func restoreFocus() {
        guard menuIsOpen else { return }
        menuIsOpen = false
        window?.makeFirstResponder(previousFocus)
        previousFocus = nil
    }
}
