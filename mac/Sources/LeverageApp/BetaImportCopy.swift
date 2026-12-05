/// The native candidate's offer to move a Docker beta workspace.
enum BetaImportCopy: OwnerFacingCopy {
    case openBeta, chooseBetaBody, chooseBeta, freshWorkspace, cancel, importWorkspace
    case resumeBeta, resumeBody, resumeImport, reopenOriginal, importStopped

    var text: String {
        switch self {
        case .openBeta: "Move your beta workspace?"
        case .chooseBetaBody:
            "Leverage found a workspace from the Docker beta. Choose it to move its tasks, history and logins to this Mac's new workspace, or start a new workspace. Docker Desktop must be running to export it. The beta's database and backups are kept as they are, but once the move finishes the beta app no longer opens this workspace."
        case .chooseBeta: "Choose Beta Workspace…"
        case .freshWorkspace: "Start New Workspace"
        case .cancel: "Cancel"
        case .importWorkspace: "Move Workspace"
        case .resumeBeta: "Finish moving the beta workspace?"
        case .resumeBody: "You can still reopen the beta as it was until this Mac's workspace has verified the copy and taken over."
        case .resumeImport: "Finish Moving"
        case .reopenOriginal: "Reopen Beta"
        case .importStopped: "The beta workspace was not moved"
        }
    }
}
