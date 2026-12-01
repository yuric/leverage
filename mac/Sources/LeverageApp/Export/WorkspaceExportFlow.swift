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

/// The File menu's Export Workspace: choose a folder, export, show it in Finder.
@MainActor
enum WorkspaceExportFlow {
    static func run(api: (any OwnerAPI)?) async {
        guard let api else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = ExportCopy.panelPrompt.text
        panel.message = ExportCopy.panelMessage.text
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        do {
            let folder = try await WorkspaceExportJob(api: api).run(into: parent)
            NSWorkspace.shared.activateFileViewerSelecting([folder])
            show(ExportCopy.savedTitle.text, ExportCopy.savedBody.text, style: .informational)
        } catch {
            show(ExportCopy.failedTitle.text, "\(ShellCopy.sentence(for: error).text) \(ExportCopy.failedBody.text)",
                 style: .warning)
        }
    }

    private static func show(_ title: String, _ body: String, style: NSAlert.Style) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = body
        alert.addButton(withTitle: ExportCopy.ok.text)
        alert.runModal()
    }
}
