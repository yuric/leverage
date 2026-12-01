/// The owner-facing sentences of Export Workspace (FR-085).
enum ExportCopy: OwnerFacingCopy {
    case menuItem
    case panelPrompt, panelMessage
    case savedTitle, savedBody
    case failedTitle, failedBody
    case ok
    // The note at the top of the Markdown file.
    case fileTitle, fileExportedAt, keepPrivateHeading, keepPrivate
    case leftOutProjects, leftOutTasks

    var text: String {
        switch self {
        case .menuItem: "Export Workspace…"
        case .panelPrompt: "Export"
        case .panelMessage:
            "Leverage saves your projects, tasks and results as readable files in a new folder. "
                + "They contain no passwords, tokens or sign-ins, but they are private: "
                + "keep them in a folder only you can open or on an encrypted disk."
        case .savedTitle: "Workspace exported"
        case .savedBody:
            "Your projects, tasks and results are saved in a new folder. Keep it private: "
                + "store it in a folder only you can open or on an encrypted disk, and do not share or upload it."
        case .failedTitle: "The export did not finish"
        case .failedBody: "Nothing was saved."
        case .ok: "OK"
        case .fileTitle: "Leverage workspace export"
        case .fileExportedAt: "Exported"
        case .keepPrivateHeading: "Keep this private"
        case .keepPrivate:
            "This file contains your tasks and their results. It contains no passwords, tokens, sessions or sign-ins. "
                + "Store it in a folder only you can open or on an encrypted disk, and do not share or upload it."
        case .leftOutProjects: "Projects left out because their content was deleted"
        case .leftOutTasks: "Tasks left out because their content was deleted"
        }
    }
}
