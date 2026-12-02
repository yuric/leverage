import Foundation

/// The task controls shared by the page and the command menu.
enum TaskPageCommand: CaseIterable, Hashable {
    case changePriority, moveToProject, hold, resume, draftContract, cancel

    var title: String {
        switch self {
        case .changePriority: CommandMenuCopy.changePriority.text
        case .moveToProject: CommandMenuCopy.moveToProject.text
        case .hold: TaskPageCopy.pauseTask.text
        case .resume: TaskPageCopy.continueTask.text
        case .draftContract: TaskPageCopy.draftDetails.text
        case .cancel: TaskPageCopy.cancelTask.text
        }
    }
}

extension TaskPageModel {
    func allows(_ action: TaskPageCommand) -> Bool {
        guard state != .notFound, state != .signedOut else { return false }
        return switch action {
        case .changePriority, .moveToProject: canChangeSettings
        case .hold: canPause
        case .resume: canContinue
        case .draftContract: canDraftDetails
        case .cancel: canCancel
        }
    }

    func perform(_ action: TaskPageCommand) async {
        guard allows(action) else { return }
        switch action {
        case .changePriority, .moveToProject: beginChangingSettings()
        case .hold: await pauseTask()
        case .resume: await continueTask()
        case .draftContract: await draftDetails()
        case .cancel: askToCancel()
        }
    }

    var openInboxItemID: UUID? {
        page?.inboxItems.filter { $0.state == .open }.min { $0.openedSeq < $1.openedSeq }?.id
    }

    func hasOpenInboxItem(_ id: UUID) -> Bool {
        page?.inboxItems.contains { $0.id == id && $0.state == .open } == true
    }
}
