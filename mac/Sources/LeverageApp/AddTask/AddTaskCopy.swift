import LeverageKit

/// The owner-facing sentences of the Add task form (MA-13, MA-15, MA-16, HM-48)
/// and of the same form on a task's page, where it changes the contract
/// (HM-49). The words come from the mockup.
enum AddTaskCopy: OwnerFacingCopy {
    case sheetTitle, promptSheetTitle, promptPlaceholder, promptExample
    case titleLabel, titlePlaceholder
    case criteriaLabel, criteriaPlaceholder, criteriaHint, criteriaHintRuleOn
    case detailsLabel, detailsPlaceholder
    case projectLabel, noProject, actionsLabel
    case actionKindLabel, actionDescription, actionDescriptionHint, addAction, removeAction
    case actionConditionPlaceholder, actionConditionShown, removeCondition
    case actionAddedByAgent, actionBecomesOwners
    case actionPublish, actionPay, actionSend, actionDelete, actionDeploy
    case priorityLabel, priorityLow, priorityNormal, priorityHigh
    case workLabel, workPlaceholder, workHint, workAttachment, clearWorkReference
    case pasteWorkLink, chooseWorkFolder, chooseFolderPrompt, noClipboardReference, workLinkSignInDetails
    case footnote, footnoteProviderRule, readyBanner, readyBannerProviderRule
    case advancedTitle, advancedSummary, customTitleLabel, customTitleHint, customTitlePlaceholder
    case advancedChecksLabel, advancedChecksPlaceholder
    case cancel, save, startTask, saving, saveAsIdea, ideaKeepsNoCriteria
    case changeTaskTitle, saveChanges, saveAndSend, editWarning, editWarningNoAgent
    case savedNotSent, promptSavedNotSent

    /// The last criterion of every task: the independent review (PRD Terms).
    case addCriterion, removeCriterion
    case reviewCriterion

    static func actionKind(_ kind: ActionKind) -> Self {
        switch kind {
        case .publish: .actionPublish
        case .pay: .actionPay
        case .send: .actionSend
        case .delete: .actionDelete
        case .deploy: .actionDeploy
        }
    }

    var text: String {
        switch self {
        case .sheetTitle: "Add task"
        case .promptSheetTitle: "Ask your team to do something"
        case .promptPlaceholder: "Describe what you need done in plain English…"
        case .promptExample:
            "Example: Update our pricing page with the new Pro tier and double-check that the annual toggle calculates 20% off."
        case .titleLabel: "What should get done?"
        case .titlePlaceholder: "Fix the totals on the invoice page"
        case .criteriaLabel: "How will you know it is done?"
        case .criteriaPlaceholder: "Totals match the sum of the lines to the cent"
        case .criteriaHint: "One thing to check on each line."
        case .criteriaHintRuleOn: "Leave this empty and the task waits in Backlog until you fill it in."
        case .detailsLabel: "Who is it for, and what must it include or avoid?"
        case .detailsPlaceholder: "Optional"
        case .projectLabel: "Project"
        case .noProject: "No project"
        case .actionsLabel: "What goes out at the end"
        case .actionKindLabel: "Action"
        case .actionDescription: "Description"
        case .actionDescriptionHint: "Describe each action before saving."
        case .addAction: "Add an action"
        case .removeAction: "Remove"
        case .actionConditionPlaceholder: "Condition (optional)"
        case .actionConditionShown: "Condition: {condition}"
        case .removeCondition: "Remove condition"
        case .actionAddedByAgent:
            "An agent added this action, so only you can approve it. Changing its kind or description makes it yours, and the approval policy or an orchestrator may then approve it."
        case .actionBecomesOwners:
            "You changed what an agent added: on save this becomes your action, and the approval policy or an orchestrator may then approve it."
        case .actionPublish: "Publish"
        case .actionPay: "Pay"
        case .actionSend: "Send"
        case .actionDelete: "Delete"
        case .actionDeploy: "Deploy a live app"
        case .priorityLabel: "Priority"
        case .priorityLow: "Low"
        case .priorityNormal: "Normal"
        case .priorityHigh: "High"
        case .workLabel: "Where the work is"
        case .workPlaceholder: "A folder on this Mac, or a link"
        case .workHint: "Optional. Leverage does not open it. Don't put sign-in details here."
        case .workAttachment: "Folder or link"
        case .clearWorkReference: "Clear"
        case .pasteWorkLink: "Paste link"
        case .chooseWorkFolder: "Choose folder on this Mac"
        case .chooseFolderPrompt: "Choose"
        case .noClipboardReference: "The clipboard has no link or folder path."
        case .workLinkSignInDetails: "That link carries sign-in details. Paste one without them."
        case .footnote: "An agent that did not build it reviews the work before it counts as done."
        case .footnoteProviderRule: "An agent from another provider reviews the work before it counts as done."
        case .readyBanner: "Ready to start right away — an independent reviewer checks the work before it's marked done."
        case .readyBannerProviderRule:
            "Ready to start right away — an independent reviewer from another provider checks the work before it's marked done."
        case .advancedTitle: "Advanced"
        case .advancedSummary: "Custom title, checks, outward actions, tags"
        case .customTitleLabel: "Custom title"
        case .customTitleHint: "Auto-generated from the first line if left blank."
        case .customTitlePlaceholder: "Optional short title for the board"
        case .advancedChecksLabel: "Specific checks to pass"
        case .advancedChecksPlaceholder: "One check per line…"
        case .cancel: "Cancel"
        case .save: "Save task"
        case .startTask: "Start task"
        case .saving: "Saving…"
        case .saveAsIdea: "Save as an idea"
        case .ideaKeepsNoCriteria:
            "An idea keeps the title and the details. Say what done looks like when you move it to Backlog."
        case .changeTaskTitle: "Change the task"
        case .saveChanges: "Save"
        case .saveAndSend: "Save and send to agents"
        case .editWarning:
            "The agent stops and the task goes back to Backlog. What has passed stays passed if you leave it as it is."
        case .editWarningNoAgent:
            "The task goes back to Backlog. What has passed stays passed if you leave it as it is."
        case .savedNotSent:
            "The task is saved in Backlog but was not sent to agents yet. Press Save task to send it again."
        case .promptSavedNotSent:
            "The task is saved in Backlog, not started yet. Press Start task to retry."
        case .addCriterion: "Add criterion"
        case .removeCriterion: "Remove criterion"
        case .reviewCriterion: ContractDraft.reviewCriterion
        }
    }
}
