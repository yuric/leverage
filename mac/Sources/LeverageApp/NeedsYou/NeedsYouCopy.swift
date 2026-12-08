import LeverageKit
import Foundation

/// The owner-facing sentences of the Needs you screen and of its
/// notifications (HM-24, HM-28, HM-29, HM-30). A sentence with a `{name}` in
/// it is filled in by `filled(_:)`. HM-24 names the words; "round" is one of
/// the ten banned words (L792), so the PRD's item name "Past the round limit"
/// reads "Sent back too many times" where it stands alone.
enum NeedsYouCopy: OwnerFacingCopy {
    case title, empty, loading

    // Account signed out.
    case signedOutHeading, signedOutBody, signInAgain, signInWaiting, signInWaitingCode
    // Token stopped working (FR-065).
    case tokenStoppedHeading, tokenStoppedBody, itsProvider, verify, remove, verifyAccount, removeAccount
    // Limit with no reset time.
    case limitHeading, limitBody, limitBodyAutomatic
    // Sent back too many times.
    case sentBackHeading, sentBackBody, letItTryOnceMore, changeTask, cancelTask
    case cancelQuestion, cancelConfirm, cancelKeep
    // The five items of the rule checks.
    case refusedHeading, refusedBody, rerunHeading, rerunBody, couldNotRunHeading, couldNotRunBody
    case noReviewerHeading, noReviewerBody
    case offlineHeading, offlineBodyOne, offlineBodyMany, offlineBodyNone, offlineBodyNotSetUp, offlineCause,
        offlineCauseSignedOut, offlineCauseLimitUntil
    case ruleLabel, reasonLabel
    case letThroughOnce, runAgain, turnRuleOff, connectAgent
    case letThroughQuestion, letThroughPlaceholder, letThroughConfirm, turnOffQuestion, turnOffConfirm, goBack
    case questionHeading, questionAssuming, questionWaiting, questionAssumption, keepAssumption, answerDifferently
    case answerTitle, sendAnswer, closeSheet
    case approvalHeading, approvalBody, approve, stop
    case publish, pay, send, delete, deploy, publishing, paying, sending, deleting, deploying
    // Hosted apps: the three items and the approval of Deploy a live app (FR-173 to FR-180).
    case snapshotFailedHeading, buildUnavailableHeading, deployFailedHeading
    case hostedCannotGoOn, snapshotFailedBody, buildUnavailableBody, buildUnavailableNoHelperBody, buildUnavailableSettingBody
    case deployFailedBody, approvedImageReworkBody
    // Live app change failed: a Share or Remove app the helper could not make (FR-187).
    case appChangeFailedHeading, appChangeFailedShareOn, appChangeFailedShareOff, appChangeFailedRemove, appChangeFailedRename
    case appChangeFailedThen, appChangeFailedThenTryAgain
    case tryAgain, waiveDeploy, approveDeploy, deployApprovalBody
    case stoppedHeading, stoppedBody, ruleStoppedAction, ownerStoppedAction, agentStoppedAction
    case startedWarning, waive, returnForRework, criteriaToReopen
    case unconfirmedHeading, unconfirmedBody, unconfirmedBeforeStart, unconfirmedAfterStart, unconfirmedStartUnknown
    case offerAgain, markDone, actionChoice, approvedByYou, anAgent, approvalUnknown
    case mentionedHeading, mentionedBody
    case accessHeading, accessBody, grantAccess
    case taskBudgetHeading, projectBudgetHeading, aProject, reportedAmount
    case raiseCap, changeBudget, resumeProject, amount, amountHint, saveAmount

    case agentTaskIncompleteHeading, agentTaskIncompleteBody, agentTasksAtLimitHeading, agentTasksAtLimitBody
    case completeContract, draftContract
    case agentRestartFailedHeading, agentRestartFailedBody, openAgents
    case reclaimedTaskWaitingHeading, reclaimedTaskWaitingBody, reclaimedTaskWaitingDuration, openTask
    case noImageToolHeading, noImageToolBody, noImageToolBodyNoHarness
    case waitCancelledHeading, waitCancelledBody, waitCancelledBodyUnknown, removeWait

    // An item whose details could not be read.
    case detailsUnavailable

    // Notifications.
    case notificationsOff, openSystemSettings, settledBeforeYouSaw
    case kindSignedOut, kindLimit, kindSentBack, kindOther, kindTokenStopped
    case kindQuestion, kindApproval, kindStopped, kindUnconfirmed, kindAccess, kindBudget
    // Names used when a read could not say.
    case aTask, anAccount

    case unavailableOption, acknowledge
    case reviewCriterionLabel, minimumStrengthLabel, taskSpendingLimit
    case solutionAmountHint, solutionIncreaseHint, other, recommended, orchestratorSource, saveResponse, settleRequest, saveNote, addComment, addedComment
    case chooseToClose, readBy, saved, tried, chooseAction

    var text: String {
        switch self {
        case .unavailableOption: "This option is no longer available."
        case .acknowledge: "OK"
        case .reviewCriterionLabel: "Independent review criterion"
        case .minimumStrengthLabel: "Minimum model strength"
        case .taskSpendingLimit: "Task spending limit in US dollars"
        case .solutionAmountHint: "Use up to six decimal places. Leave it empty for no limit."
        case .solutionIncreaseHint: "Enter a cap above both the current cap and the reported spend, with up to six decimal places."
        case .orchestratorSource: "The orchestrator"
        case .other: "Other"
        case .recommended: "Recommended"
        case .saveResponse: "Save response"
        case .settleRequest: "Settle the request"
        case .saveNote: "Save note"
        case .addComment: "Add comment"
        case .addedComment: "Added to the task's comments"
        case .chooseToClose: "Choose a solution above to resolve this item."
        case .readBy: "Read by {agent}"
        case .saved: "Saved"
        case .tried: "What the agent tried"
        case .chooseAction: "Choose the action"
        case .title: "Needs you"
        case .empty: "Nothing needs you right now."
        case .loading: "Looking for what needs you…"

        case .signedOutHeading: "{account} is signed out"
        case .signedOutBody:
            "{task} stopped because {account} is signed out and no other account can take over. Sign in again to continue."
        case .signInAgain: "Sign in again"
        case .signInWaiting: "Waiting for you to sign in in the window that opened"
        case .signInWaitingCode: "Finish signing in to {tool} in your browser, then paste the authorization code here."

        case .tokenStoppedHeading: "{account} stopped working"
        case .tokenStoppedBody:
            "{task} stopped because {account} no longer works. If you fixed it at {provider}, choose Verify and the task continues. If not, remove it."
        case .itsProvider: "its provider"
        case .verify: "Verify"
        case .remove: "Remove"
        case .verifyAccount: "Verify {account}"
        case .removeAccount: "Remove {account}"

        case .limitHeading: "{account} is at its limit"
        case .limitBody:
            "{task} is waiting. {provider} did not say when {account} is available again. When it is, choose Verify on {account} in Credentials and the task continues."
        case .limitBodyAutomatic:
            "{task} is waiting. {provider} did not say when {account} is available again. Leverage looks every 10 minutes and continues by itself when it is. You can also choose Verify on {account} in Credentials."

        case .sentBackHeading: "{task} was sent back {count} times"
        case .sentBackBody: "It is paused until you choose what happens next."
        case .letItTryOnceMore: "Let it try once more"
        case .changeTask: "Change the task"
        case .cancelTask: "Cancel task"
        case .cancelQuestion: "Cancel this task?"
        case .cancelConfirm: "Cancel task"
        case .cancelKeep: "Keep it"

        case .refusedHeading: "Every agent was turned away"
        case .refusedBody:
            "A rule turned away every agent that could build {task}. It waits until you choose what happens next."
        case .rerunHeading: "Checked too many times"
        case .rerunBody:
            "{task} was checked as many times as the rule allows, and it did not pass. It waits until you choose what happens next."
        case .couldNotRunHeading: "A check could not run"
        case .couldNotRunBody:
            "A check on {task} could not run, so the task waits. Run it again, let it through, or turn the rule off."
        case .noReviewerHeading: "No agent may review this"
        case .noReviewerBody:
            "{task} is built and waits for a review, but no connected agent may review it. Connect an agent from another provider, or turn the rule off. It continues on its own when an agent may review it."
        case .offlineHeading: "The agent that checks tasks is offline"
        case .offlineBodyOne: "{count} check is waiting. It starts on its own when the agent is back."
        case .offlineBodyMany: "{count} checks are waiting. They start on their own when the agent is back."
        case .offlineBodyNone: "Checks wait until the agent is back, and then start on their own."
        case .offlineBodyNotSetUp: "No agent is set up to check tasks. Connect one in Agents."
        case .offlineCause: "The cause is {account}. Look at it in Credentials."
        case .offlineCauseSignedOut: "{account} is signed out. Look at it in Credentials."
        case .offlineCauseLimitUntil: "{account} is at its limit until {time}. Look at it in Credentials."
        case .ruleLabel: "Rule"
        case .reasonLabel: "Reason"
        case .letThroughOnce: "Let it through once"
        case .runAgain: "Run it again"
        case .turnRuleOff: "Turn the rule off"
        case .connectAgent: "Connect an agent"
        case .letThroughQuestion: "Why are you letting it through?"
        case .letThroughPlaceholder: "Your reason"
        case .letThroughConfirm: "Let it through"
        case .turnOffQuestion: "Turn this rule off for every task?"
        case .turnOffConfirm: "Turn it off"
        case .goBack: "Go back"
        case .questionHeading: "{agent} asked while working on {task}"
        case .questionAssuming: "It is assuming {assumption} and has kept working."
        case .questionWaiting: "It is waiting for your answer."
        case .questionAssumption: "It is assuming {assumption}."
        case .keepAssumption: "Keep that"
        case .answerDifferently: "Answer differently"
        case .answerTitle: "Your answer"
        case .sendAnswer: "Send answer"
        case .closeSheet: "Cancel"
        case .approvalHeading: "{action}?"
        case .approvalBody: "{task} passed its review. {action} cannot be undone."
        case .approve: "Approve"
        case .stop: "Do not {verb}"
        case .publish: "Publish"
        case .pay: "Pay"
        case .send: "Send"
        case .delete: "Delete"
        case .publishing: "Publishing"
        case .paying: "Paying"
        case .sending: "Sending"
        case .deleting: "Deleting"
        case .deploy: "Deploy"
        case .deploying: "Putting the app online"
        case .snapshotFailedHeading: "Work snapshot failed"
        case .buildUnavailableHeading: "Build not possible"
        case .deployFailedHeading: "Deploy failed"
        case .hostedCannotGoOn: "{task} can't go on yet."
        case .snapshotFailedBody:
            "Try again, or waive Deploy a live app and the review goes on with the work folder."
        case .buildUnavailableBody: "It is built as soon as Docker is open."
        case .buildUnavailableNoHelperBody: "It is built as soon as Leverage is open."
        case .buildUnavailableSettingBody: "It is built as soon as that setting is on."
        case .approvedImageReworkBody:
            "Send this task back for rework to build it again. The new build needs your approval."
        case .deployFailedBody:
            "Try again puts the same approved build online. Waive takes down only what this deploy made."
        case .appChangeFailedHeading: "Couldn't change the live app"
        case .appChangeFailedShareOn: "Leverage couldn't share the app of “{task}”."
        case .appChangeFailedShareOff: "Leverage couldn't make the app of “{task}” private."
        case .appChangeFailedRename: "Leverage couldn't rename the app of “{task}”."
        case .appChangeFailedRemove: "Leverage couldn't remove the app of “{task}”. It is still online."
        case .appChangeFailedThen: "Open the task to try again."
        case .appChangeFailedThenTryAgain: "Try again, or open the task."
        case .tryAgain: "Try again"
        case .waiveDeploy: "Waive"
        case .approveDeploy: "Approve deploy"
        case .deployApprovalBody:
            "{task} passed its review and was built on this Mac. Approve deploy puts this build online: {description}."
        case .stoppedHeading: "{verb} was stopped"
        case .stoppedBody: "The task is waiting for you to choose what happens next."
        case .ruleStoppedAction: "A rule stopped this action."
        case .ownerStoppedAction: "You stopped this action."
        case .agentStoppedAction: "{agent} stopped this action."
        case .startedWarning: "Something may already have gone out."
        case .waive: "Skip it"
        case .returnForRework: "Send the task back"
        case .criteriaToReopen: "Choose the parts of the work the agent should do again."
        case .unconfirmedHeading: "Did {action} happen?"
        case .unconfirmedBody: "{agent} was to {action}, approved by {who}, and stopped responding {when}."
        case .unconfirmedBeforeStart: "before it said it had started"
        case .unconfirmedAfterStart: "after it said it had started"
        case .unconfirmedStartUnknown: "before its progress could be confirmed"
        case .offerAgain: "Ask {agent} again"
        case .markDone: "It was done"
        case .actionChoice: "{choice} ({description})"
        case .approvedByYou: "you"
        case .anAgent: "An agent"
        case .approvalUnknown: "an agent"
        case .mentionedHeading: "{agent} mentioned you"
        case .mentionedBody: "Reply to the agent or dismiss its mention."
        case .accessHeading: "{agent} needs access"
        case .accessBody: "Give the agent the access it needs to continue."
        case .grantAccess: "I have given access"
        case .taskBudgetHeading: "{task} reached its spending limit"
        case .projectBudgetHeading: "{project} reached its budget"
        case .aProject: "A project"
        case .reportedAmount: "{amount} reported"
        case .raiseCap: "Raise the limit"
        case .changeBudget: "Change the budget"
        case .resumeProject: "Continue anyway"
        case .amount: "Amount in US dollars"
        case .amountHint: "Use up to two decimal places. Leave it empty for no limit."
        case .saveAmount: "Save"
        case .agentTaskIncompleteHeading: "A task an agent added needs its contract"
        case .agentTaskIncompleteBody: "“{task}” is waiting in the Backlog."
        case .agentTasksAtLimitHeading: "Agents have added 50 open tasks"
        case .agentTasksAtLimitBody: "When one of those tasks is done or cancelled, agents can add another."
        case .completeContract: "Complete the contract"
        case .draftContract: "Ask a planner to draft it"
        case .agentRestartFailedHeading: "{agent} stopped and needs you"
        case .agentRestartFailedBody: "Leverage tried three times to get it running again. Choose Start to try again."
        case .openAgents: "Open Agents"
        case .reclaimedTaskWaitingHeading: "No agent has picked up this task"
        case .reclaimedTaskWaitingBody: "“{task}” returned to Ready. {agent} stopped reporting."
        case .reclaimedTaskWaitingDuration: "It has waited {time}."
        case .waitCancelledHeading: "Waits for a cancelled task"
        case .waitCancelledBody:
            "“{task}” still waits for {cancelled}, which was cancelled. Remove the wait to offer the task to an agent, "
                + "open it, or cancel it too."
        case .waitCancelledBodyUnknown:
            "“{task}” still waits for a cancelled task. Remove the wait to offer the task to an agent, open it, or "
                + "cancel it too."
        case .removeWait: "Remove the wait"
        case .noImageToolHeading: "Needs an agent with an image tool"
        case .noImageToolBody:
            "“{task}” makes a picture, and no agent that is on has an image tool. Connect or turn on an agent the app "
                + "runs with {harnesses}, or connect one of your own by HTTP calls that has an image tool. The task goes "
                + "on when it does."
        case .noImageToolBodyNoHarness:
            "“{task}” makes a picture, and no agent that is on has an image tool. Connect an agent of your own by "
                + "HTTP calls that has an image tool. The task goes on when it does."
        case .openTask: "Open task"

        case .detailsUnavailable: "The details could not be read."

        case .notificationsOff:
            "Notifications are off for Leverage. Turn them on in System Settings to be told when something needs you."
        case .openSystemSettings: "Open System Settings"
        case .settledBeforeYouSaw: "This was settled before you saw it."
        case .kindSignedOut: "Account signed out"
        case .kindLimit: "Limit with no reset time"
        case .kindSentBack: "Sent back too many times"
        case .kindOther: "Something needs you"
        case .kindTokenStopped: "A token stopped working"
        case .kindQuestion: "A question needs your answer"
        case .kindApproval: "An action needs your approval"
        case .kindStopped: "An action was stopped"
        case .kindUnconfirmed: "An action could not be confirmed"
        case .kindAccess: "An agent needs access"
        case .kindBudget: "A spending limit was reached"

        case .aTask: "A task"
        case .anAccount: "An account"
        }
    }
}

extension NeedsYouCopy {
    static func numbered(_ number: Int, text: String) -> String { "\(number). \(text)" }

    static func needed(for kind: NeedsYouItem) -> String? {
        switch kind {
        case .questionPassedOn: "Answer the agent’s question."
        case .accessRequest: "Tell the agent whether it has the access it needs."
        case .approval: "Decide whether the agent may carry out this action."
        case .stoppedAction: "Choose how to continue after the action stopped."
        case .unconfirmedAction: "Confirm what happened to the action."
        case .pastRoundLimit: "Choose whether the agent should try again."
        case .refusedForEveryAgent: "Choose how to make the task available to an agent."
        case .checkPastRerunLimit, .checkCouldNotRun: "Choose how to continue after the check stopped."
        case .taskBudgetReached: "Decide whether to raise the task’s spending limit."
        case .accountSignedOut: "Sign in to the account to continue."
        case .tokenStopped: "Check the token or remove it."
        case .limitWithNoResetTime: closingCondition(kind)
        case .noReviewerEligible: "Choose how to get this task reviewed."
        case .agentTaskIncomplete: "Finish the task’s contract or ask an agent to draft it."
        case .reclaimedTaskWaiting: closingCondition(kind)
        case .noImageTool, .waitCancelled: closingCondition(kind)
        default: nil
        }
    }

    static func closingCondition(_ kind: NeedsYouItem) -> String {
        switch kind {
        case .limitWithNoResetTime: "This closes when the account has capacity again."
        case .noReviewerEligible: "This closes when a connected agent can review this task."
        case .reclaimedTaskWaiting: "This closes when an agent picks up the task, it is returned, or it is cancelled."
        case .noImageTool: "This closes when an agent with an image tool connects or is turned on, or the task is cancelled."
        case .waitCancelled: "This closes when the wait is removed or changed, or the task is cancelled."
        case .accountSignedOut: "This closes when this account is verified or the task can continue."
        case .tokenStopped: "This closes when the token is verified or removed, or the task can continue."
        case .agentTaskIncomplete: "This closes when the contract changes or the task is cancelled."
        default: chooseToClose.text
        }
    }
}
