import LeverageKit

/// The owner-facing sentences of the task page and its log (MA-28, MA-29). A
/// sentence with a `{name}` in it is filled in by `filled(_:)`.
///
/// MA-29 names the second button "Allow one more round", but "round" is one of
/// the ten words the plain-language rule bans (L792), so it reads "Allow one
/// more try".
enum TaskPageCopy: OwnerFacingCopy {
    case loading, noTask

    // The sections.
    case sectionDetails, sectionCriteria, sectionWork, history, comments, activity
    case workNotGiven, emptyLog, noEvidence
    case emptyComments, writeComment, addComment, commentTooLong, writeAnswer, answerQuestion, sendAnswer, answer
    case actionCondition, actionAddedBy, actionBuilderReport, sectionActions, askedBy, answeredBy, inReplyTo, waitingForAnswer, approvedBy, you, leverage
    case publish, pay, send, delete, deploy
    case actionContracted, actionAwaitingBuild, actionRequested, actionApproved, actionStarted, actionStopped, actionWaived, actionRevoked, actionDone

    // A criterion and its evidence.
    case criterionOpen, criterionStarted, criterionPassed
    case evidenceLink, evidenceNote

    // What the owner can do.
    case sendToAgents, sending, backlogHint
    case pausedAtLimit, allowOneMoreTry, cancelTask, moveToBacklog, pauseTask, continueTask, changeTask
    case cancelQuestion, cancelExplanation, cancelActionStarted, keepTask, working
    case taskActions, taskSettings, taskSettingsProject, noProject, currentProject, spendingLimit, noSpendingLimit, invalidSpendingLimit
    case deleteContent, deleteContentQuestion, deleteContentExplanation, keepContent, deletedTask, contentDeleted

    // The log's sentences.
    case anAgent, aPartOfTheTask
    case logCreated, logCreatedByAgent, logContractChanged, logReady, logClaimed, logBriefingRead
    case logCriterionStarted, logCriterionPassed, logCriterionReopened
    case logEvidenceLink, logEvidenceNote, logSubmitted
    case logReviewStarted, logReviewReleased, logReviewLeaseExpired, logReviewPassed
    case logReviewFailed, logReviewFailedList, logReturnedForRework, logDone, logCancelled
    case logOfferedAfterBlockedRelease
    case logReleasedBlocked
    case logChatMessagePosted, logChatMessageDeleted, logMentionCreated
    case logMentionStarted, logMentionAttemptEnded, logMentionReplied
    case logMentionWithdrawn, logMentionRearmed, logTaskDelegated
    case logTaskDelegationCleared, logTaskTagAdded, logTaskTagChanged
    case logTaskTagResolved, logTaskTagRemoved, logTaskLabelsChanged
    case logLabelCreated, logLabelChanged, logLabelRemoved
    case logViewSaved, logViewRemoved, logInboxNoteAdded, logInboxRevised
    case logSeatCapabilitiesDeclared, logAccessResponseSaved, logAccessResponseRead
    case logReleasedUnable, logReleasedNotSuited, logReleasedStopping, logReleasedSwitchedOff
    case logReleasedRemoved, logReleasedNewPrompt, logReleasedOther, logLeaseExpired
    case logPausedAtLimit, logPaused, logNoLongerPaused

    // Additional task and workspace events shared with Activity.
    case logTaskChanged, logTaskReassigned
    case logCommentAdded, logCommentAddedByAgent
    case logQuestionAsked, logQuestionAskedWaiting, logQuestionAnswered
    case logQuestionAnsweredByOwner, logQuestionAnsweredFromRecord, logQuestionDecided, logQuestionOverturned
    case logActionRequested, logActionApproved, logActionApprovedByOwner, logActionApprovedByAgent, logActionLeaseGranted
    case logActionStopped, logActionStarted, logActionReportedDone, logActionMarkedDone
    case logActionWaived, logActionWithdrawn, logActionRevoked, logActionOverturnRecorded
    case logCredentialAdded, logCredentialRenamed, logCredentialCeilingChanged, logCredentialRemoved, logCredentialOrderChanged
    case logSeatConnected, logSeatRemoved
    case logSeatRestartQueued, logSeatRestartExhausted, logSeatRestartReset, logChoseStart
    case logRuleCreated, logRuleChanged, logRuleEnabled, logRuleDisabled, logRuleReverted, logRuleRemoved
    case logProjectBuildCommandsChanged
    case logCostReported, logProjectBudgetChanged, logProjectCreated, logProjectPaused, logProjectResumed, logBriefChanged
    case logWorkspaceSettingsChanged, logWorkspaceAccountBound, logTaskContentDeleted, logProjectContentDeleted

    // The log's sentences for an interruption, a handoff, a wait and a continuation (HM-43).
    case logLimitReached, logLimitReachedIn, logLimitReachedModel, logLimitResets
    case logSignedOutStopped, logSignedOutFound, logVerified, logSwitched, logSwitchedFrom
    case logWaitingForAccount, logWaitingForSignIn, logOwnerPaused, logAgentPaused
    case logAccountAvailable, logAccountSignedInAgain, logOwnerContinued, logAgentResumed, logWaitsForAccount
    case logPromoted, logReturned, logReturnedNoAgent
    case logInboxSignedOut, logInboxLimit, logInboxPastLimit, logInboxOther, logInboxSettled
    case logChoseTryAgain, logChoseChange, logChoseSignIn
    case logSeatPaused, logSeatResumed, logSeatChanged
    case logReviewStoppedLimit, logReviewStoppedSignedOut
    case backAtWork, backAtWorkAtOnce, notBackAtWork, endedBeforeBackAtWork

    // The Timing section (RD-28) and the plain name of each step (RM-1).
    case sectionTiming, timingTotal, timingBeforeIdeas, timingSoFar
    case stepIdea, stepDraft, stepWaitContract, stepCheck, stepWaitReady, stepBriefing, stepBuild, stepFinish
    case stepWaitReview, stepReview, stepWaitBuilder, stepRework, stepWaitOwner, stepWaitSeat, stepWaitLimit, stepDeploy

    // The checklist (RD-28, RD-49): a line for each check, and what the owner can do with it.
    case sectionChecks, checkPassed, checkFailed, checkNotApplicable, checkApplied, checkError, checkWithdrawn
    case checkBeingChecked, checkTooManyTimes, aCheck
    case wordingOf, checkWaited, checkRan, checkAttempt, checkerApp, checkerModel, onFailBlock, onFailWarn
    case youLetItThrough, youLetItThroughWhy
    case letThroughOnce, runItAgain

    // The sheet that asks why a check is let through once (RD-29, RD-48).
    case letThroughTitle, letThroughExplain, letThroughReasonLabel, letThroughReasonPlaceholder
    case letThroughConfirm, letThroughSending, letThroughCancel

    // What the page says while a check runs, and about a draft of the details (RD-27, RD-37).
    case beingChecked, beingCheckedBy
    case draftDetails, draftQueued, draftWriting, draftNotWritten

    // The log's sentences for the rule checks, the work behind them and the new waits (milestone 4).
    case logCheckQueued, logCheckStarted, logCheckPassed, logCheckFailed, logCheckNotApplicable, logCheckApplied
    case logCheckAppliedRefused, logCheckAppliedEscalated, logCheckAppliedSameBuilder, logCheckError
    case logCheckWithdrawn, logCheckOther
    case logJobQueuedCheck, logJobQueuedDraft, logJobQueuedOther
    case logJobClaimedCheck, logJobClaimedDraft, logJobClaimedOther
    case logJobFinishedCheck, logJobFinishedDraft, logJobFinishedOther
    case logJobTimedOut, logJobRequeued, logJobWithdrawn
    case logHoldContractIncomplete, logHoldCheckError, logHoldRerunLimit, logHoldClaimGateFailed
    case logInboxEveryAgentTurnedAway, logInboxCheckedTooManyTimes, logInboxCheckCouldNotRun
    case logInboxNoReviewer, logInboxOrchestratorOffline
    case logChoseLetThrough, logChoseRunAgain, logChoseTurnRuleOff

    case logReleasedDeliverOff, logChoseCompleteContract, logChoseDraftContract

    // The log's sentences for Deploy a live app (FR-173 to FR-180).
    case logSnapshotRecorded, logBuildRequested, logImageRecorded, logDeployStarted, logDeployDone, logDeployStopped
    case logHoldSnapshotFailed, logHoldBuildUnavailable, logHoldDeployFailed, logChoseTryAgainDeploy
    case logHoldNoImageTool
    case logShareOn, logShareOff, logAppRemoved
    case logAppRenamedByOwner, logAppRenamedByAdmin, logAppRenamedByOwnerAlone, logAppRenamedByAdminAlone

    var text: String {
        switch self {
        case .loading: "Loading the task…"
        case .noTask: "That is no longer there."

        case .sectionDetails: "Details"
        case .sectionCriteria: "How you will know it is done"
        case .sectionWork: "Where the work is"
        case .history: "Task history"
        case .comments: "Comments"
        case .activity: "Activity"
        case .workNotGiven: "Not given yet"
        case .emptyLog: "Nothing has happened yet."
        case .noEvidence: "No evidence yet"
        case .emptyComments: "No comments yet."
        case .writeComment: "Write a comment"
        case .addComment: "Add comment"
        case .commentTooLong: "Use {limit} characters or fewer."
        case .writeAnswer: "Write an answer"
        case .answerQuestion: "Answer “{question}”"
        case .sendAnswer: "Send answer"
        case .answer: "Answer"
        case .sectionActions: "What goes out at the end"
        case .askedBy: "Asked by {name}"
        case .answeredBy: "Answered by {name}"
        case .inReplyTo: "In reply to “{question}”"
        case .waitingForAnswer: "Waiting for your answer."
        case .approvedBy: "Approved by {name}"
        case .actionCondition: "Condition: {condition}"
        case .actionAddedBy: "Added by {name}"
        case .actionBuilderReport: "Builder's report: {value}"
        case .you: "You"
        case .leverage: "Leverage"
        case .publish: "Publish"
        case .pay: "Pay"
        case .send: "Send"
        case .delete: "Delete"
        case .deploy: "Deploy a live app"
        case .actionContracted: "Not yet asked"
        case .actionAwaitingBuild: "Waiting for the build"
        case .actionRequested: "Being checked"
        case .actionApproved: "Approved"
        case .actionStarted: "Started"
        case .actionStopped: "Stopped"
        case .actionWaived: "Skipped"
        case .actionRevoked: "Cancelled"
        case .actionDone: "Done"

        case .criterionOpen: "Not started"
        case .criterionStarted: "In progress"
        case .criterionPassed: "Done"
        case .evidenceLink: "Link"
        case .evidenceNote: "Note"

        case .sendToAgents: "Send to agents"
        case .sending: "Sending…"
        case .backlogHint: "This task is waiting in Backlog. Check what done looks like, then send it to agents."
        case .pausedAtLimit: "Sent back too many times. Paused."
        case .allowOneMoreTry: "Allow one more try"
        case .cancelTask: "Cancel task"
        case .cancelQuestion: "Cancel this task?"
        case .cancelExplanation: "Any agent working on it stops. This can't be undone."
        case .cancelActionStarted: "An action may already have gone out."
        case .keepTask: "Keep task"
        case .taskActions: "Task actions"
        case .taskSettings: "Task settings"
        case .taskSettingsProject: "Project"
        case .noProject: "No project"
        case .currentProject: "Current project"
        case .spendingLimit: "Spending limit"
        case .noSpendingLimit: "No limit"
        case .invalidSpendingLimit: "Enter an amount in US dollars with up to two decimal places, or leave it empty."
        case .deleteContent: "Delete content"
        case .deleteContentQuestion: "Delete this task’s content?"
        case .deleteContentExplanation: "This deletes the task’s content. Backups made earlier can still contain it until they are replaced. Its timing and activity stay in the record."
        case .keepContent: "Keep content"
        case .deletedTask: "Deleted task"
        case .contentDeleted: "This task’s content was deleted."
        case .working: "One moment…"

        case .anAgent: "An agent"
        case .aPartOfTheTask: "a part of the task"
        case .logCreated: "You added the task."
        case .logCreatedByAgent: "{agent} added the task."
        case .logReleasedDeliverOff:
            "{agent} was not allowed to hand tasks in any more, so the task went back to Ready."
        case .logChoseCompleteContract: "You completed the contract."
        case .logChoseDraftContract: "You asked a planner to draft the contract."
        case .logContractChanged: "The details were saved."
        case .logReady: "The task is ready for an agent to pick up."
        case .logClaimed: "{agent} took the task."
        case .logBriefingRead: "{agent} read the briefing."
        case .logCriterionStarted: "{agent} started on {criterion}."
        case .logCriterionPassed: "{agent} finished {criterion}."
        case .logCriterionReopened: "{criterion} needs more work."
        case .logEvidenceLink: "{agent} added a link to {criterion}."
        case .logEvidenceNote: "{agent} added a note to {criterion}."
        case .logSubmitted: "{agent} handed in the work for review."
        case .logReviewStarted: "{agent} started reviewing the work."
        case .logReviewReleased: "{agent} stepped away from the review. Another reviewer will take it."
        case .logReviewLeaseExpired: "The reviewer stopped responding, so the review went back to waiting."
        case .logReviewPassed: "{agent} approved the work."
        case .logReviewFailed: "{agent} sent the work back."
        case .logReviewFailedList: "{agent} sent the work back. Not done yet: {list}."
        case .logReturnedForRework: "The work went back to the builder to fix."
        case .logDone: "The work passed review. The task is done."
        case .logCancelled: "You cancelled the task."
        case .logOfferedAfterBlockedRelease: "The agent can take this task again."
        case .logReleasedBlocked: "{agent} gave the task back because a Blocked tag was still open."
        case .logChatMessagePosted: "A message was posted in Chat."
        case .logChatMessageDeleted: "The content of a chat message was deleted."
        case .logMentionCreated: "A mention was added."
        case .logMentionStarted: "An agent started answering a mention."
        case .logMentionAttemptEnded: "An agent stopped answering a mention."
        case .logMentionReplied: "An agent replied to a mention."
        case .logMentionWithdrawn: "A mention was withdrawn."
        case .logMentionRearmed: "An agent was asked again."
        case .logTaskDelegated: "The task was delegated to an agent."
        case .logTaskDelegationCleared: "Any eligible agent can take the task."
        case .logTaskTagAdded: "A tag was added to the task."
        case .logTaskTagChanged: "A task tag changed."
        case .logTaskTagResolved: "A Blocked tag was resolved."
        case .logTaskTagRemoved: "A task tag was removed."
        case .logTaskLabelsChanged: "The task’s labels changed."
        case .logLabelCreated: "A label was created."
        case .logLabelChanged: "A label changed."
        case .logLabelRemoved: "A label was removed."
        case .logViewSaved: "A view was saved."
        case .logViewRemoved: "A view was removed."
        case .logInboxNoteAdded: "A note was added in Needs you."
        case .logInboxRevised: "An item in Needs you changed."
        case .logSeatCapabilitiesDeclared: "An agent reported what it can do."
        case .logAccessResponseSaved: "A response was saved on the access request."
        case .logAccessResponseRead: "The asking agent read the access response."
        case .logReleasedUnable: "{agent} could not carry on, so the task went back to waiting."
        case .logReleasedNotSuited: "{agent} said the task does not suit it, so the task went back to waiting."
        case .logReleasedStopping: "{agent} was stopped, so the task went back to waiting."
        case .logReleasedSwitchedOff: "{agent} was switched off, so the task went back to waiting."
        case .logReleasedRemoved: "{agent} was removed, so the task went back to waiting."
        case .logReleasedNewPrompt: "A new prompt was issued, so the task went back to waiting."
        case .logReleasedOther: "{agent} stopped working on the task, so it went back to waiting."
        case .logLeaseExpired: "The agent stopped responding, so the task went back to waiting."
        case .logPausedAtLimit: "Sent back too many times. Paused."
        case .logPaused: "The task was paused."
        case .logNoLongerPaused: "The task is no longer paused."
        case .logTaskChanged: "The task’s settings were saved."
        case .logTaskReassigned: "The task now needs a stronger agent."
        case .logCommentAdded: "You added a comment."
        case .logCommentAddedByAgent: "{agent} added a comment."
        case .logQuestionAsked: "{agent} asked a question."
        case .logQuestionAskedWaiting: "{agent} asked a question and is waiting for an answer."
        case .logQuestionAnswered: "The question was answered."
        case .logQuestionAnsweredByOwner: "You answered the question."
        case .logQuestionAnsweredFromRecord: "{agent} answered the question from the record."
        case .logQuestionDecided: "{agent} decided how to answer the question."
        case .logQuestionOverturned: "You overturned the answer."
        case .logActionRequested: "The action was requested."
        case .logActionApproved: "The action was approved."
        case .logActionApprovedByOwner: "You approved the action."
        case .logActionApprovedByAgent: "{agent} approved the action."
        case .logActionLeaseGranted: "{agent} can now carry out the action."
        case .logActionStopped: "The action was stopped."
        case .logActionStarted: "{agent} said it was starting the action."
        case .logActionReportedDone: "{agent} reported that the action was done."
        case .logActionMarkedDone: "You marked the action done."
        case .logActionWaived: "You skipped the action."
        case .logActionWithdrawn: "The action will need to be requested again."
        case .logActionRevoked: "The action’s approval was cancelled."
        case .logActionOverturnRecorded: "You overturned the approval. The action was already done, so nothing changed."
        case .logCredentialAdded: "{account} was added."
        case .logCredentialRenamed: "You renamed {account}."
        case .logCredentialCeilingChanged: "You changed the spend limit per run of {account}."
        case .logCredentialRemoved: "You removed an account."
        case .logCredentialOrderChanged: "You moved {account} in the handoff order."
        case .logSeatConnected: "{agent} was connected."
        case .logSeatRemoved: "{agent} was removed."
        case .logSeatRestartQueued: "Leverage will start {agent} again."
        case .logSeatRestartExhausted: "Leverage stopped trying to start {agent}."
        case .logSeatRestartReset: "Leverage can restart {agent} again if needed."
        case .logChoseStart: "You chose Start."
        case .logRuleCreated: "A rule was added."
        case .logRuleChanged: "Changes to a rule were saved."
        case .logRuleEnabled: "A rule was turned on."
        case .logRuleDisabled: "A rule was turned off."
        case .logRuleReverted: "A rule was restored to its default settings."
        case .logRuleRemoved: "A rule was removed."
        case .logCostReported: "{agent} reported usage and spending."
        case .logProjectBuildCommandsChanged: "The project’s build commands changed."
        case .logProjectBudgetChanged: "The project’s budget changed."
        case .logProjectCreated: "A project was created."
        case .logProjectPaused: "The project was paused."
        case .logProjectResumed: "The project resumed."
        case .logBriefChanged: "The project brief changed."
        case .logWorkspaceSettingsChanged: "The workspace settings were saved."
        case .logWorkspaceAccountBound: "The workspace was linked to its Leverage account."
        case .logTaskContentDeleted: "You deleted the task’s content."
        case .logProjectContentDeleted: "You deleted the project’s content."
        case .moveToBacklog: "Move to Backlog"
        case .pauseTask: "Pause this task"
        case .continueTask: "Continue this task"
        case .changeTask: "Change the task"

        case .logLimitReached: "{account} reached its limit."
        case .logLimitReachedIn: "{account} reached its {window} limit."
        case .logLimitReachedModel: "{account} reached its limit for one model."
        case .logLimitResets: "It resets at {time}."
        case .logSignedOutStopped: "{account} was signed out, so {agent} stopped."
        case .logSignedOutFound: "{account} was found signed out when it was checked."
        case .logVerified: "{account} was signed in again."
        case .logSwitched: "{agent} went on with {account} from the saved work."
        case .logSwitchedFrom: "{agent} moved from {from} to {account} and went on from the saved work."
        case .logWaitingForAccount: "The task is waiting for {account} to be available again."
        case .logWaitingForSignIn: "The task is paused until {account} is signed in again."
        case .logOwnerPaused: "You paused the task."
        case .logAgentPaused: "The agent working on the task was paused, so it is waiting."
        case .logAccountAvailable: "{account} is available again, so the task goes on."
        case .logAccountSignedInAgain: "{account} is signed in again, so the task goes on."
        case .logOwnerContinued: "You continued the task."
        case .logAgentResumed: "The agent was resumed, so the task goes on."
        case .logWaitsForAccount: "It is waiting for an account to be available."
        case .logPromoted: "You moved the idea to Backlog."
        case .logReturned: "The agent stopped and the task went back to Backlog."
        case .logReturnedNoAgent: "The task went back to Backlog."
        case .logInboxSignedOut: "An account is signed out. This needs you: sign in again."
        case .logInboxLimit: "An account is at its limit and did not say when it is available again. This needs you."
        case .logInboxPastLimit: "The task was sent back too many times. This needs you."
        case .logInboxOther: "This needs you."
        case .logInboxSettled: "That no longer needs you."
        case .logChoseTryAgain: "You let it try once more."
        case .logChoseChange: "You changed the task."
        case .logChoseSignIn: "You signed in again."
        case .logSeatPaused: "{agent} was paused."
        case .logSeatResumed: "{agent} was resumed."
        case .logSeatChanged: "{agent} was changed."
        case .logReviewStoppedLimit:
            "The review stopped because {account} reached its limit. It waits for a reviewer with an available account."
        case .logReviewStoppedSignedOut:
            "The review stopped because {account} was signed out. It waits for a reviewer with an available account."
        case .backAtWork: "Back at work after {duration}."
        case .backAtWorkAtOnce: "Back at work at once."
        case .notBackAtWork: "Not back at work yet."
        case .endedBeforeBackAtWork: "The task ended before the work started again."

        case .sectionTiming: "Timing"
        case .timingTotal: "Total"
        case .timingBeforeIdeas: "Before it left Ideas"
        case .timingSoFar: "so far"
        case .stepIdea: "Idea"
        case .stepDraft: "Writing the details"
        case .stepWaitContract: "Waiting for details"
        case .stepCheck: "Being checked"
        case .stepWaitReady: "Waiting for an agent"
        case .stepBriefing: "Reading the task"
        case .stepBuild: "Building"
        case .stepFinish: "Carrying out what goes out"
        case .stepWaitReview: "Waiting for a reviewer"
        case .stepReview: "Reviewing"
        case .stepWaitBuilder: "Waiting for its agent"
        case .stepRework: "Fixing after review"
        case .stepWaitOwner: "Waiting for you"
        case .stepWaitSeat: "Agent paused"
        case .stepWaitLimit: "Waiting for an account"
        case .stepDeploy: "Putting the app online"

        case .sectionChecks: "Checks"
        case .checkPassed: "Passed"
        case .checkFailed: "Did not pass"
        case .checkNotApplicable: "Did not apply"
        case .checkApplied: "Applied"
        case .checkError: "Could not run"
        case .checkWithdrawn: "Not needed any more"
        case .checkBeingChecked: "Being checked"
        case .checkTooManyTimes: "Checked too many times"
        case .aCheck: "A check"
        case .wordingOf: "wording {number} of {date}"
        case .checkWaited: "waited {time}"
        case .checkRan: "ran {time}"
        case .checkAttempt: "try {number}: {times}"
        case .checkerApp: "Leverage checks this itself"
        case .checkerModel: "An agent checks this"
        case .onFailBlock: "Stop the task"
        case .onFailWarn: "Only note it"
        case .youLetItThrough: "You let it through"
        case .youLetItThroughWhy: "You let it through: {reason}"
        case .letThroughOnce: "Let it through once"
        case .runItAgain: "Run it again"

        case .letThroughTitle: "Let “{rule}” through once?"
        case .letThroughExplain:
            "The check is set aside this one time and the task goes on. Say why, so the log shows it."
        case .letThroughReasonLabel: "Why are you letting it through?"
        case .letThroughReasonPlaceholder: "The details are in the ticket"
        case .letThroughConfirm: "Let it through once"
        case .letThroughSending: "Sending…"
        case .letThroughCancel: "Cancel"

        case .beingChecked: "Being checked"
        case .beingCheckedBy: "Being checked: {rules}"
        case .draftDetails: "Draft the details"
        case .draftQueued: "Waiting for an agent to write the details."
        case .draftWriting: "An agent is writing the details."
        case .draftNotWritten: "The details could not be written. Try again, or write them yourself."

        case .logCheckQueued: "“{rule}” is waiting to be checked."
        case .logCheckStarted: "“{rule}” is being checked."
        case .logCheckPassed: "“{rule}” passed."
        case .logCheckFailed: "“{rule}” did not pass."
        case .logCheckNotApplicable: "“{rule}” did not apply."
        case .logCheckApplied: "“{rule}” was applied."
        case .logCheckAppliedRefused: "“{rule}” turned a reviewer away."
        case .logCheckAppliedEscalated: "“{rule}” moved the task to a stronger model."
        case .logCheckAppliedSameBuilder: "“{rule}” left the fix with the same agent."
        case .logCheckError: "“{rule}” could not run."
        case .logCheckWithdrawn: "“{rule}” is not needed any more."
        case .logCheckOther: "“{rule}” was checked."
        case .logJobQueuedCheck: "The check is waiting for an agent that checks tasks."
        case .logJobQueuedDraft: "The details are waiting for an agent to write them."
        case .logJobQueuedOther: "Something is waiting for an agent."
        case .logJobClaimedCheck: "{agent} started on the check."
        case .logJobClaimedDraft: "{agent} started writing the details."
        case .logJobClaimedOther: "{agent} took it up."
        case .logJobFinishedCheck: "{agent} finished the check."
        case .logJobFinishedDraft: "{agent} wrote the details."
        case .logJobFinishedOther: "{agent} finished it."
        case .logJobTimedOut: "The agent did not answer in time."
        case .logJobRequeued: "It was put back to wait for another agent."
        case .logJobWithdrawn: "It is not needed any more."
        case .logHoldContractIncomplete: "The task needs details before it can be sent to agents."
        case .logHoldCheckError: "A check could not run, so the task waits for you."
        case .logHoldRerunLimit: "A check ran on the same work too many times, so the task waits for you."
        case .logHoldClaimGateFailed: "Every agent that tried to take the task was turned away, so it waits for you."
        case .logInboxEveryAgentTurnedAway: "Every agent was turned away. This needs you."
        case .logInboxCheckedTooManyTimes: "Checked too many times. This needs you."
        case .logInboxCheckCouldNotRun: "A check could not run. This needs you."
        case .logInboxNoReviewer: "No agent may review this. This needs you."
        case .logInboxOrchestratorOffline: "The agent that checks tasks is offline."
        case .logChoseLetThrough: "You let it through once."
        case .logChoseRunAgain: "You ran the check again."
        case .logChoseTurnRuleOff: "You turned the rule off."
        case .logSnapshotRecorded: "Leverage copied the work for its review."
        case .logBuildRequested: "Leverage asked this Mac to build the app."
        case .logImageRecorded: "The app was built on this Mac."
        case .logDeployStarted: "Leverage started putting the app online."
        case .logDeployDone: "The app is online."
        case .logDeployStopped: "Leverage stopped putting the app online."
        case .logHoldSnapshotFailed: "The work could not be copied for its review, so the task waits for you."
        case .logHoldBuildUnavailable: "The app could not be built on this Mac, so the task waits for you."
        case .logHoldDeployFailed: "The app could not be put online, so the task waits for you."
        case .logHoldNoImageTool: "No connected agent has an image tool, so the task waits for one."
        case .logChoseTryAgainDeploy: "You tried it again."
        case .logShareOn: "You turned Share on, so anyone with the link can open the app."
        case .logShareOff: "You turned Share off, so only you can open the app."
        case .logAppRemoved: "You removed the app, its database and its images."
        case .logAppRenamedByOwner: "You renamed the app to {address}."
        case .logAppRenamedByAdmin: "An admin renamed the app to {address}."
        case .logAppRenamedByOwnerAlone: "You renamed the app."
        case .logAppRenamedByAdminAlone: "An admin renamed the app."
        }
    }

    static func actionKind(_ kind: ActionKind) -> TaskPageCopy {
        switch kind {
        case .publish: .publish
        case .pay: .pay
        case .send: .send
        case .delete: .delete
        case .deploy: .deploy
        }
    }

    static func actionState(_ state: ActionState) -> TaskPageCopy {
        switch state {
        case .contracted: .actionContracted
        case .awaitingBuild: .actionAwaitingBuild
        case .requested: .actionRequested
        case .approved: .actionApproved
        case .started: .actionStarted
        case .stopped: .actionStopped
        case .waived: .actionWaived
        case .revoked: .actionRevoked
        case .done: .actionDone
        }
    }

    /// The plain name of a step (RM-1).
    static func stepName(_ kind: StepKind) -> TaskPageCopy {
        switch kind {
        case .idea: .stepIdea
        case .draft: .stepDraft
        case .waitContract: .stepWaitContract
        case .check: .stepCheck
        case .waitReady: .stepWaitReady
        case .briefing: .stepBriefing
        case .build: .stepBuild
        case .finish: .stepFinish
        case .waitReview: .stepWaitReview
        case .review: .stepReview
        case .waitBuilder: .stepWaitBuilder
        case .rework: .stepRework
        case .waitOwner: .stepWaitOwner
        case .waitSeat: .stepWaitSeat
        case .waitLimit: .stepWaitLimit
        case .deploy: .stepDeploy
        }
    }
}
