import SwiftUI

/// Presenting over the window while the setup spotlight is showing (OB-34 of
/// docs/onboarding/PRD.md). Each of these presents exactly as SwiftUI's
/// modifier of the same name does and also tells setup that something is
/// open, so the spotlight steps aside until it closes. The app presents
/// sheets, popovers, dialogs and alerts only through them, which a test
/// checks; outside the shell's environment they only present.
extension View {
    func spotlightSheet<Content: View>(
        isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss, content: content)
            .setupSheetOpen(isPresented.wrappedValue)
    }

    func spotlightSheet<Item: Identifiable, Content: View>(
        item: Binding<Item?>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        sheet(item: item, onDismiss: onDismiss, content: content)
            .setupSheetOpen(item.wrappedValue != nil)
    }

    func spotlightPopover<Content: View>(
        isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        popover(isPresented: isPresented, content: content)
            .setupSheetOpen(isPresented.wrappedValue)
    }

    func spotlightConfirmationDialog<Actions: View>(
        _ title: String, isPresented: Binding<Bool>, titleVisibility: Visibility = .automatic,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        confirmationDialog(title, isPresented: isPresented, titleVisibility: titleVisibility, actions: actions)
            .setupSheetOpen(isPresented.wrappedValue)
    }

    func spotlightConfirmationDialog<Actions: View, Message: View>(
        _ title: String, isPresented: Binding<Bool>, titleVisibility: Visibility = .automatic,
        @ViewBuilder actions: () -> Actions, @ViewBuilder message: () -> Message
    ) -> some View {
        confirmationDialog(
            title, isPresented: isPresented, titleVisibility: titleVisibility, actions: actions, message: message)
            .setupSheetOpen(isPresented.wrappedValue)
    }

    func spotlightConfirmationDialog<Data, Actions: View>(
        _ title: String, isPresented: Binding<Bool>, titleVisibility: Visibility = .automatic, presenting data: Data?,
        @ViewBuilder actions: (Data) -> Actions
    ) -> some View {
        confirmationDialog(
            title, isPresented: isPresented, titleVisibility: titleVisibility, presenting: data, actions: actions)
            .setupSheetOpen(isPresented.wrappedValue)
    }

    func spotlightConfirmationDialog<Data, Actions: View, Message: View>(
        _ title: String, isPresented: Binding<Bool>, titleVisibility: Visibility = .automatic, presenting data: Data?,
        @ViewBuilder actions: (Data) -> Actions, @ViewBuilder message: (Data) -> Message
    ) -> some View {
        confirmationDialog(
            title, isPresented: isPresented, titleVisibility: titleVisibility, presenting: data,
            actions: actions, message: message)
            .setupSheetOpen(isPresented.wrappedValue)
    }

    func spotlightAlert<Actions: View, Message: View>(
        _ title: String, isPresented: Binding<Bool>,
        @ViewBuilder actions: () -> Actions, @ViewBuilder message: () -> Message
    ) -> some View {
        alert(title, isPresented: isPresented, actions: actions, message: message)
            .setupSheetOpen(isPresented.wrappedValue)
    }

    /// Tells setup whether this view has something open over the window, for
    /// a presenter that cannot use the modifiers above. Prefer them.
    func setupSheetOpen(_ isOpen: Bool) -> some View {
        modifier(SetupSheetReporter(isOpen: isOpen))
    }
}

/// Reports one presenter to `SetupModel` as it opens and closes, and as
/// closed when it leaves the screen. Each presenter reports under an
/// identity of its own, so one closing does not end another.
private struct SetupSheetReporter: ViewModifier {
    let isOpen: Bool
    @Environment(ScreenContext.self) private var context: ScreenContext?
    @State private var presenter = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { context?.setup.presenter(presenter, isOpen: isOpen) }
            .onChange(of: isOpen) { _, open in context?.setup.presenter(presenter, isOpen: open) }
            .onDisappear { context?.setup.presenter(presenter, isOpen: false) }
    }
}
