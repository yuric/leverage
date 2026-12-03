import AppKit
import Foundation
import LeverageKit

/// Reads the export through the signed-in owner API and writes it into a new
/// folder of `parent`. Kept apart from the panel and the alert so it can be
/// tested.
struct WorkspaceExportJob: Sendable {
    let api: any OwnerAPI
    var now: @Sendable () -> Date = { Date() }

    func run(into parent: URL) async throws -> URL {
        let export = try await api.workspaceExport()
        return try WorkspaceExportWriter.write(export, into: parent, at: now())
    }
}

/// The folder chooser, Finder and the alert Export Workspace uses, apart from
/// the flow so a test can stand in for them.
@MainActor
struct WorkspaceExportModals {
    /// The folder to export into; nil when the owner cancels.
    var chooseFolder: () -> URL?
    var reveal: (URL) -> Void
    var show: (_ title: String, _ body: String, _ style: NSAlert.Style) -> Void

    static let appKit = WorkspaceExportModals(
        chooseFolder: {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = ExportCopy.panelPrompt.text
            panel.message = ExportCopy.panelMessage.text
            return panel.runModal() == .OK ? panel.url : nil
        },
        reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
        show: { title, body, style in
            let alert = NSAlert()
            alert.alertStyle = style
            alert.messageText = title
            alert.informativeText = body
            alert.addButton(withTitle: ExportCopy.ok.text)
            alert.runModal()
        })
}

/// The File menu's Export Workspace: choose a folder, export, show it in Finder.
/// The chooser and the alert are modal windows outside SwiftUI, so each one
/// tells setup it is open while it shows, and the spotlight steps aside (OB-34).
@MainActor
enum WorkspaceExportFlow {
    static func run(api: (any OwnerAPI)?, setup: SetupModel?, modals: WorkspaceExportModals = .appKit) async {
        guard let api else { return }
        guard let parent = whileShown(setup, modals.chooseFolder) else { return }
        do {
            let folder = try await WorkspaceExportJob(api: api).run(into: parent)
            modals.reveal(folder)
            whileShown(setup) { modals.show(ExportCopy.savedTitle.text, ExportCopy.savedBody.text, .informational) }
        } catch {
            let body = "\(ShellCopy.sentence(for: error).text) \(ExportCopy.failedBody.text)"
            whileShown(setup) { modals.show(ExportCopy.failedTitle.text, body, .warning) }
        }
    }

    /// Runs a modal window, reported to setup as an open presenter until it returns.
    @discardableResult
    private static func whileShown<T>(_ setup: SetupModel?, _ modal: () -> T) -> T {
        let presenter = UUID()
        setup?.presenter(presenter, isOpen: true)
        defer { setup?.presenter(presenter, isOpen: false) }
        return modal()
    }
}
