import Foundation

/// The task controls shared by the page and the command menu.
enum TaskPageCommand: CaseIterable, Hashable {
    case addTag, changeTag, removeTag, resolveTag
    case delegate, clearDelegate, setLabels
    case changePriority, moveToProject, hold, resume, draftContract, cancel

    var title: String {
        switch self {
        case .addTag: TaskTagCopy.add
        case .changeTag: TaskTagCopy.change
        case .removeTag: TaskTagCopy.remove
        case .resolveTag: TaskTagCopy.resolve
        case .delegate: ChatCopy.delegateTo.text
        case .clearDelegate: ChatCopy.clearDelegate.text
        case .setLabels: WorkspaceLabelCopy.setLabels.text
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
        guard state != .notFound, state != .signedOut, !isBusy else { return false }
        return switch action {
        case .addTag: canManageTags && (page?.tags?.count ?? 0) < 20
        case .removeTag: canManageTags && !(page?.tags ?? []).isEmpty
        case .changeTag: canManageTags && (page?.tags ?? []).contains { !changeTargets(for: $0.tag).isEmpty }
        case .resolveTag: canManageTags && (page?.tags ?? []).contains { $0.tag.blocksWork || $0.tag.isWaiting }
        case .delegate: !delegateChoices.isEmpty
        case .clearDelegate: canClearDelegate
        case .changePriority, .moveToProject, .setLabels: canChangeSettings
        case .hold: canPause
        case .resume: canContinue
        case .draftContract: canDraftDetails
        case .cancel: canCancel
        }
    }

    func perform(_ action: TaskPageCommand) async {
        guard allows(action) else { return }
        switch action {
        case .addTag, .changeTag, .removeTag, .resolveTag: tagCommand = action
        case .delegate: showsDelegatePicker = true
        case .setLabels: showsLabelPicker = true
        case .clearDelegate: await changeDelegate(to: nil)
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
