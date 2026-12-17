import LeverageKit
import SwiftUI

@main
struct LeverageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var themes = ThemeSelection()
    @State private var settingsAreOpen = false
    @State private var model = AppModel(
        runtime: Live.runtime(),
        makeOwnerAPI: { url, token in OwnerClient(baseURL: url, sessionToken: token) })

    var body: some Scene {
        Window(ShellCopy.appName.text, id: Self.windowID) {
            WindowRoot(model: model, delegate: delegate, settingsAreOpen: settingsAreOpen)
                .leverageTheme(themes.activeTheme)
                .environment(\.themeLayout, themes.layout)
                .preferredColorScheme(themes.appearance.colorScheme)
                .onChange(of: themes.appearance, initial: true) { _, chosen in chosen.apply() }
                .task { await themes.refresh() }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1040, height: 700)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(ShellCopy.addTask.text) { model.screens?.navigator.presentAddTask() }
                    .keyboardShortcut(MainWindowShortcut.addTask.key)
                    .disabled(!model.isSignedIn)
            }
            CommandGroup(after: .newItem) {
                Button(ExportCopy.menuItem.text) {
                    let api = model.screens?.owner, setup = model.screens?.setup
                    Task { await WorkspaceExportFlow.run(api: api, setup: setup) }
                }
                .disabled(!model.isSignedIn)
            }
            CommandGroup(before: .appTermination) {
                Button(ShellCopy.signOut.text) { Task { await model.signOut() } }
                    .disabled(!model.canSignOut)
                Divider()
            }
            CommandMenuCommands()
        }

        Settings {
            VStack(spacing: 0) {
                AppearanceSettingsView(model: themes)
                if let sharing = model.screens?.interactions {
                    InteractionSettings(sharing: sharing)
                }
                if model.canDeleteHostedAccount {
                    AccountSettingsView(makeDeletion: { [model] in
                        AccountDeletionModel(delete: { try await model.deleteHostedAccount(password: $0) },
                                             export: {
                                                 await WorkspaceExportFlow.run(
                                                     api: model.screens?.owner, setup: model.screens?.setup)
                                             })
                    })
                }
                AppVersionView()
            }
                .leverageTheme(themes.activeTheme)
                .environment(\.themeLayout, themes.layout)
                .preferredColorScheme(themes.appearance.colorScheme)
                .onChange(of: themes.appearance, initial: true) { _, chosen in chosen.apply() }
                .onChange(of: settingsAreOpen) { _, open in
                    if open { Task { await themes.refresh() } }
                }
                .background { SettingsWindowPresence(isOpen: $settingsAreOpen).frame(width: 0, height: 0) }
        }
    }

    static let windowID = "main"
}

/// The window's content, and the two things only the window can tell the
/// delegate: how to open the window again, and what to finish before quitting.
private struct WindowRoot: View {
    let model: AppModel
    let delegate: AppDelegate
    let settingsAreOpen: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        RootView(model: model, settingsAreOpen: settingsAreOpen)
            .task {
                #if LEVERAGE_GUEST_REHEARSAL
                await RehearsalDriver.run(model)
                #else
                await model.launch()
                #endif
            }
            .onAppear {
                delegate.openMainWindow = { openWindow(id: LeverageApp.windowID) }
                #if LEVERAGE_GUEST_REHEARSAL
                delegate.terminationWork = { await RehearsalDriver.quit(model) }
                #else
                delegate.terminationWork = { await model.prepareToQuit() }
                #endif
            }
    }
}
