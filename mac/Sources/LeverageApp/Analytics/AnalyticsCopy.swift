import Foundation
import LeverageKit

/// The Analytics section of the Rules tab (FR-155 to FR-169). It follows the
/// owner-facing copy rule: "agent", never "seat"; "waiting on you", never
/// "hold"; and every amount of money says "reported".
enum AnalyticsCopy: OwnerFacingCopy {
    // The top row and the section's states.
    case title, hint, periodLabel, projectLabel, refresh, refreshHint, readAt, loading, empty, retry
    case periodToday, periodLast7Days, periodLast30Days, periodLast90Days, periodAllTime
    case allProjects, noProject

    // Words every card uses.
    case dash, notRecordedBefore, removed, contentDeleted, removedAgent, removedRule, removedCredential
    case unnamedCredential, selfConnected, noneInPeriod, reported, tokens, reportedWithTokens, shareOf
    case timeAndShare, medianAndP90, showTasksHint, openTaskHint, lineValue
    case countsEvents, countsSteps, countsChecks, countsRecovery, countsNow, countsAllTime

    // The summary.
    case summaryDone, summaryMedian, summaryFirstReview, summarySpend

    // Throughput (FR-157).
    case throughput, added, addedByYou, addedFromGallery, addedByAgents, sentToReady, done, cancelled
    case returnedToBacklog, sentBackForRework, letGoByAgent, takenBackQuiet, timeToDone, timeInIdeas
    case chartDoneByDay, chartDoneByWeek, chartLegend, chartBar

    // Where the time went (FR-158).
    case time, total, classWorking, classWaiting, classRuleCheck, ideasApart
    case stepIdea, stepDraft, stepWaitContract, stepCheck, stepWaitReady, stepBriefing, stepBuild, stepFinish
    case stepWaitReview, stepReview, stepWaitBuilder, stepRework, stepWaitOwner, stepWaitSeat, stepWaitLimit
    case stepDeploy

    // Waiting (FR-159).
    case waiting, waitingOnYou, waitingForAccount, waitingToStart, waitingToStartLimit, waitingToStartOther
    case waitingForReviewer, reviewNoRule, needsYou, needsYouLine, questions, asked, notAnswered, timeToAnswer
    case basisRecord, basisDecision, basisOwner
    case reasonOwnerQuestion, reasonOwnerApproval, reasonAccess, reasonBudget, reasonProjectPaused
    case reasonContractIncomplete, reasonCheckError, reasonRoundsExceeded, reasonActionStopped
    case reasonActionUnconfirmed, reasonClaimGateFailed, reasonRerunLimit, reasonOwnerHold, reasonSeatPaused
    case reasonCredentialLimit, reasonCredentialSignedOut, reasonSnapshotFailed, reasonBuildUnavailable
    case reasonDeployFailed, reasonNoImageTool
    case itemQuestion, itemApproval, itemStoppedAction, itemUnconfirmedAction, itemPastLimit, itemRefused
    case itemCheckTooOften, itemCheckCouldNotRun, itemAccess, itemTaskBudget, itemProjectBudget
    case itemSignedOut, itemTokenStopped, itemLimitNoReset, itemNoReviewer, itemOrchestratorOffline
    case itemAgentTaskIncomplete, itemAgentTasksAtLimit, itemAgentRestartFailed, itemReclaimedTask
    case itemSubscription, itemSnapshotFailed, itemBuildUnavailable, itemDeployFailed, itemAppChangeFailed, itemAgentMentionedYou
    case itemNoImageTool
    case itemWaitCancelled

    // Criteria (FR-160).
    case criteria, onCriterion, unattributed, byAgent, agentBuild, reviewCriterion, reworkHeading, reworkTry
    case topCriteria

    // Reviews (FR-161).
    case reviews, passed, failed, failedOnCriteria, failedByRule, byReviewer, reviewerLine, failedByBuilder
    case triesToDone, doneOnTry, doneAtFirstReview, movedToStrongerModel, sentBackTooOften
    case reviewsLetGo, reviewsTakenBackQuiet

    // Rule checks (FR-162).
    case ruleChecks, noRuleChecks, tries, averageWait, averageRun, keptTasksWaiting, letThrough
    case resultPassed, resultFailed, resultNotApplicable, resultApplied, resultError, resultWithdrawn
    case resultLetThroughAfterTries, resultUnfinished

    // Interruptions (FR-163).
    case interruptions, byAccount, accountLine, byLimit, windowFiveHour, windowWeekly, windowPerModel, windowSpend
    case jobInterruptions, jobLine, jobRuleCheck, jobQuestion, jobApproval, jobContractDraft, jobProposeSolutions
    case recovery, recoveredByHandoff, recoveredByAgent, recoveredByTaskEnding, recoveryStillWaiting
    case recoveryTime, longest, aboveTarget, noCeiling, waitedForAccount, handoffs, handoffLine
    case restarts, restarted, stoppedRepeatedly, restartsReset

    // Spend (FR-164).
    case spend, loginNote, chartSpendByDay, chartSpendByWeek, chartTokensByDay, chartTokensByWeek, chartSpendBar
    case byProject, topTasks, byWork, byCredential, budgets, budgetLine, noBudget, overCap
    case workBuilding, workReviewing, workRuleCheck, workQuestion, workApproval, workContractDraft, workReplying
    case workOther

    // By agent (FR-165).
    case agents, workingTime, builtDone, reviewsEnded, firstReviewShare, onCriterionShare
    case agentInterruptions, agentRestarts

    // Outward actions (FR-166).
    case outwardActions, requested, approvedByYou, approvedByOrchestrator, reportedDone, markedDone, waived
    case stopped, withdrawn, approvalTakenBack, timeToApproval, approvalsOverturned, answersOverturned

    // Work in progress (FR-167).
    case workInProgress, openTasks, whereNow, openLongest, openFor

    // The tasks behind a figure (FR-169).
    case listTotal, listOne, listEmpty, listLoading, close
    case stateIdeas, stateBacklog, stateReady, stateWorking, stateInReview, stateFinishing, stateDone
    case stateCancelled

    var text: String {
        switch self {
        case .title: "Analytics"
        case .hint: "Figures across tasks for the period and project you pick. They are not updated live."
        case .periodLabel: "Period"
        case .projectLabel: "Project"
        case .refresh: "Refresh"
        case .refreshHint: "Reads the figures again"
        case .readAt: "Read at {time}"
        case .loading: "Loading the figures…"
        case .empty: "Nothing happened in this period yet."
        case .retry: "Try again"
        case .periodToday: "Today"
        case .periodLast7Days: "Last 7 days"
        case .periodLast30Days: "Last 30 days"
        case .periodLast90Days: "Last 90 days"
        case .periodAllTime: "All time"
        case .allProjects: "All projects"
        case .noProject: "No project"

        case .dash: "—"
        case .notRecordedBefore: "Not recorded before {date}"
        case .removed: "Removed"
        case .contentDeleted: "Content deleted"
        case .removedAgent: "Removed agent"
        case .removedRule: "Removed rule"
        case .removedCredential: "Removed credential"
        case .unnamedCredential: "Credential with no name"
        case .selfConnected: "Agents that connect on their own"
        case .noneInPeriod: "None in this period."
        case .reported: "{amount} reported"
        case .tokens: "{count} tokens"
        case .reportedWithTokens: "{amount} reported · {count} tokens"
        case .shareOf: "{share} · {count} of {total}"
        case .timeAndShare: "{time} · {share}"
        case .medianAndP90: "Median {median} · 90th percentile {p90}"
        case .showTasksHint: "Shows these tasks"
        case .openTaskHint: "Opens the task"
        case .lineValue: "{label}: {value}"
        case .countsEvents: "Counts what happened in the period."
        case .countsSteps: "Counts time inside the period. Steps still open count to the time of the read."
        case .countsChecks: "Counts each check in the period its first try was queued in, with all the spend reported for it, whenever reported."
        case .countsRecovery: "Counts each interruption in the period it started in."
        case .countsNow: "As it is now, whatever the period."
        case .countsAllTime: "For all time, not the period."

        case .summaryDone: "Tasks Done"
        case .summaryMedian: "Median time to Done"
        case .summaryFirstReview: "Done at the first review"
        case .summarySpend: "Reported spend"

        case .throughput: "Throughput"
        case .added: "Added"
        case .addedByYou: "Added by you"
        case .addedFromGallery: "Added from the Imaginarium"
        case .addedByAgents: "Added by agents"
        case .sentToReady: "Sent to Ready"
        case .done: "Done"
        case .cancelled: "Cancelled"
        case .returnedToBacklog: "Back to Backlog after the details changed"
        case .sentBackForRework: "Sent back for rework"
        case .letGoByAgent: "Let go by an agent"
        case .takenBackQuiet: "Taken back after an agent went quiet"
        case .timeToDone: "Time to Done"
        case .timeInIdeas: "Time in Ideas"
        case .chartDoneByDay: "Done by day"
        case .chartDoneByWeek: "Done by week"
        case .chartLegend: "Bars are tasks Done. The lines are tasks added and cancelled."
        case .chartBar: "{date}: {done} Done, {added} added, {cancelled} cancelled"

        case .time: "Where the time went"
        case .total: "Total"
        case .classWorking: "Working"
        case .classWaiting: "Waiting"
        case .classRuleCheck: "Rule checks"
        case .ideasApart: "Time in Ideas, apart from the total"
        case .stepIdea: "In Ideas"
        case .stepDraft: "Writing the details"
        case .stepWaitContract: "Waiting for details"
        case .stepCheck: "Being checked"
        case .stepWaitReady: "Waiting for an agent to start"
        case .stepBriefing: "Reading the task"
        case .stepBuild: "Building"
        case .stepFinish: "Carrying out what goes out"
        case .stepWaitReview: "Waiting for a reviewer"
        case .stepReview: "Reviewing"
        case .stepWaitBuilder: "Waiting for its agent"
        case .stepRework: "Fixing after review"
        case .stepWaitOwner: "Waiting on you"
        case .stepWaitSeat: "Agent paused"
        case .stepWaitLimit: "Waiting for an account"
        case .stepDeploy: "Putting the app online"

        case .waiting: "Waiting"
        case .waitingOnYou: "Waiting on you"
        case .waitingForAccount: "Waiting for an account"
        case .waitingToStart: "Waiting for an agent to start"
        case .waitingToStartLimit: "Because accounts were at their limit"
        case .waitingToStartOther: "For any other reason"
        case .waitingForReviewer: "Waiting for a reviewer"
        case .reviewNoRule: "No rule"
        case .needsYou: "Needs you items opened"
        case .needsYouLine: "{opened} opened · {open} still open · median {time} to settle"
        case .questions: "Questions asked"
        case .asked: "Asked"
        case .notAnswered: "Not answered yet"
        case .timeToAnswer: "Median time to the answer"
        case .basisRecord: "Answered from the record"
        case .basisDecision: "Decided by the orchestrator"
        case .basisOwner: "Answered by you"
        case .reasonOwnerQuestion: "A question for you"
        case .reasonOwnerApproval: "An approval for you"
        case .reasonAccess: "An access request"
        case .reasonBudget: "A budget reached"
        case .reasonProjectPaused: "Project paused"
        case .reasonContractIncomplete: "Details incomplete"
        case .reasonCheckError: "A check that could not run"
        case .reasonRoundsExceeded: "Sent back too often"
        case .reasonActionStopped: "An outward action stopped"
        case .reasonActionUnconfirmed: "An outward action not confirmed"
        case .reasonClaimGateFailed: "Every agent turned away"
        case .reasonRerunLimit: "A check that ran too often"
        case .reasonOwnerHold: "Paused by you"
        case .reasonSeatPaused: "Agent paused"
        case .reasonCredentialLimit: "An account at its limit"
        case .reasonCredentialSignedOut: "An account signed out"
        case .reasonSnapshotFailed: "A work snapshot that failed"
        case .reasonBuildUnavailable: "A build that was not possible"
        case .reasonDeployFailed: "A deploy that failed"
        case .reasonNoImageTool: "An agent with an image tool"
        case .itemQuestion: "Questions passed on to you"
        case .itemApproval: "Approvals"
        case .itemStoppedAction: "Stopped actions"
        case .itemUnconfirmedAction: "Actions not confirmed"
        case .itemPastLimit: "Tasks sent back too often"
        case .itemRefused: "Tasks every agent turned away"
        case .itemCheckTooOften: "Checks that ran too often"
        case .itemCheckCouldNotRun: "Checks that could not run"
        case .itemAccess: "Access requests"
        case .itemTaskBudget: "Task caps reached"
        case .itemProjectBudget: "Project budgets reached"
        case .itemSignedOut: "Accounts signed out"
        case .itemTokenStopped: "Tokens that stopped working"
        case .itemLimitNoReset: "Limits with no reset time"
        case .itemNoReviewer: "No agent could review"
        case .itemOrchestratorOffline: "The orchestrator was offline"
        case .itemAgentTaskIncomplete: "Agent tasks left incomplete"
        case .itemAgentTasksAtLimit: "Agents at their task limit"
        case .itemAgentRestartFailed: "Agents that stopped repeatedly"
        case .itemReclaimedTask: "Taken-back tasks not picked up"
        case .itemAgentMentionedYou: "Agent mentions"
        case .itemSubscription: "Subscription payments"
        case .itemSnapshotFailed: "Work snapshots that failed"
        case .itemBuildUnavailable: "Builds not possible"
        case .itemDeployFailed: "Deploys that failed"
        case .itemAppChangeFailed: "Live app changes that failed"
        case .itemNoImageTool: "Picture tasks waiting for an image tool"
        case .itemWaitCancelled: "Tasks waiting for a cancelled task"

        case .criteria: "Criteria"
        case .onCriterion: "Building on a criterion"
        case .unattributed: "Building with no criterion named"
        case .byAgent: "By agent"
        case .agentBuild: "{on} on a criterion · {off} with none named"
        case .reviewCriterion: "The review criterion: waiting and reviewing"
        case .reworkHeading: "Fixing after review"
        case .reworkTry: "Try {count}"
        case .topCriteria: "Criteria with the most build time"

        case .reviews: "Reviews"
        case .passed: "Passed"
        case .failed: "Failed"
        case .failedOnCriteria: "Failed on criteria"
        case .failedByRule: "Failed by a rule check"
        case .byReviewer: "By reviewer"
        case .reviewerLine: "{passed} passed · {failed} failed"
        case .failedByBuilder: "Failed reviews by the agent that built"
        case .triesToDone: "Tries to Done"
        case .doneOnTry: "Done on try {count}"
        case .doneAtFirstReview: "Done at the first review"
        case .movedToStrongerModel: "Moved to a stronger model"
        case .sentBackTooOften: "Sent back too often and waiting on you"
        case .reviewsLetGo: "Reviews let go by an agent"
        case .reviewsTakenBackQuiet: "Reviews taken back after an agent went quiet"

        case .ruleChecks: "Rule checks"
        case .noRuleChecks: "No rule checks in this period."
        case .tries: "Tries"
        case .averageWait: "Average wait to start"
        case .averageRun: "Average run time"
        case .keptTasksWaiting: "Kept tasks waiting"
        case .letThrough: "Let through by you"
        case .resultPassed: "Passed"
        case .resultFailed: "Failed"
        case .resultNotApplicable: "Did not apply"
        case .resultApplied: "Applied"
        case .resultError: "Could not run"
        case .resultWithdrawn: "Withdrawn"
        case .resultLetThroughAfterTries: "Let through after too many tries"
        case .resultUnfinished: "Not finished"

        case .interruptions: "Interruptions"
        case .byAccount: "By account"
        case .accountLine: "{limits} limits · {signOuts} sign-outs"
        case .byLimit: "By limit"
        case .windowFiveHour: "5-hour limit"
        case .windowWeekly: "Weekly limit"
        case .windowPerModel: "Model limit"
        case .windowSpend: "Spend limit"
        case .jobInterruptions: "Checks and other jobs, counted on their own"
        case .jobLine: "{work} on {account}"
        case .jobRuleCheck: "Rule checks"
        case .jobQuestion: "Questions"
        case .jobApproval: "Approvals"
        case .jobContractDraft: "Drafting details"
        case .jobProposeSolutions: "Suggesting solutions"
        case .recovery: "Recovery"
        case .recoveredByHandoff: "Another account took over at once"
        case .recoveredByAgent: "An agent continued the work"
        case .recoveredByTaskEnding: "The task ended first"
        case .recoveryStillWaiting: "Still waiting"
        case .recoveryTime: "Recovery time"
        case .longest: "Longest"
        case .aboveTarget: "Above the target of {time}"
        case .noCeiling: "No ceiling set"
        case .waitedForAccount: "Tasks waited for an account"
        case .handoffs: "Handoffs"
        case .handoffLine: "{from} to {to}"
        case .restarts: "Agent restarts"
        case .restarted: "Restarted"
        case .stoppedRepeatedly: "Stopped repeatedly"
        case .restartsReset: "Restart count reset by finished work"

        case .spend: "Spend"
        case .loginNote: "Runs on a login report tokens, not spend, so their spend isn't shown."
        case .chartSpendByDay: "Reported spend by day"
        case .chartSpendByWeek: "Reported spend by week"
        case .chartTokensByDay: "Tokens by day"
        case .chartTokensByWeek: "Tokens by week"
        case .chartSpendBar: "{date}: {amount} reported, {count} tokens"
        case .byProject: "By project"
        case .topTasks: "Tasks with the most spend"
        case .byWork: "By the work it paid for"
        case .byCredential: "By credential"
        case .budgets: "Budgets"
        case .budgetLine: "{amount} reported of {budget}"
        case .noBudget: "{amount} reported, no budget"
        case .overCap: "Tasks that reached their cap"
        case .workBuilding: "Building"
        case .workReviewing: "Reviewing"
        case .workRuleCheck: "Rule checks"
        case .workQuestion: "Answering questions"
        case .workApproval: "Approving actions"
        case .workContractDraft: "Drafting details"
        case .workReplying: "Replying in chat"
        case .workOther: "Other work"

        case .agents: "By agent"
        case .workingTime: "Working time"
        case .builtDone: "Built and Done"
        case .reviewsEnded: "Reviews ended"
        case .firstReviewShare: "Built and Done at the first review"
        case .onCriterionShare: "Building time on a criterion"
        case .agentInterruptions: "Interruptions"
        case .agentRestarts: "Restarts"

        case .outwardActions: "Outward actions"
        case .requested: "Asked to go out"
        case .approvedByYou: "Approved by you"
        case .approvedByOrchestrator: "Approved by the orchestrator"
        case .reportedDone: "Reported done by an agent"
        case .markedDone: "Marked done by you"
        case .waived: "Waived"
        case .stopped: "Stopped"
        case .withdrawn: "Withdrawn"
        case .approvalTakenBack: "Approval taken back"
        case .timeToApproval: "Time to approval"
        case .approvalsOverturned: "Approvals you overturned"
        case .answersOverturned: "Orchestrator answers you overturned"

        case .workInProgress: "Work in progress"
        case .openTasks: "Tasks not Done or Cancelled"
        case .whereNow: "Where they are now"
        case .openLongest: "Open the longest"
        case .openFor: "{step} for {time}"

        case .listTotal: "{count} tasks"
        case .listOne: "1 task"
        case .listEmpty: "No tasks."
        case .listLoading: "Loading the tasks…"
        case .close: "Close"
        case .stateIdeas: "Ideas"
        case .stateBacklog: "Backlog"
        case .stateReady: "Ready"
        case .stateWorking: "Working"
        case .stateInReview: "In review"
        case .stateFinishing: "Finishing"
        case .stateDone: "Done"
        case .stateCancelled: "Cancelled"
        }
    }

    static func period(_ period: AnalyticsPeriod) -> Self {
        switch period {
        case .today: .periodToday
        case .last7Days: .periodLast7Days
        case .last30Days: .periodLast30Days
        case .last90Days: .periodLast90Days
        case .allTime: .periodAllTime
        }
    }

    static func stepClass(_ stepClass: StepClass) -> Self {
        switch stepClass {
        case .working: .classWorking
        case .waiting: .classWaiting
        case .ruleCheck: .classRuleCheck
        }
    }

    /// A step kind in plain words (FR-158).
    static func step(_ kind: StepKind) -> Self {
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

    /// What a wait on the owner was for (FR-159).
    static func reason(_ reason: HoldReason) -> Self {
        switch reason {
        case .ownerQuestion: .reasonOwnerQuestion
        case .ownerApproval: .reasonOwnerApproval
        case .access: .reasonAccess
        case .budget: .reasonBudget
        case .projectPaused: .reasonProjectPaused
        case .contractIncomplete: .reasonContractIncomplete
        case .checkError: .reasonCheckError
        case .roundsExceeded: .reasonRoundsExceeded
        case .actionStopped: .reasonActionStopped
        case .actionUnconfirmed: .reasonActionUnconfirmed
        case .claimGateFailed: .reasonClaimGateFailed
        case .rerunLimit: .reasonRerunLimit
        case .ownerHold: .reasonOwnerHold
        case .seatPaused: .reasonSeatPaused
        case .credentialLimit: .reasonCredentialLimit
        case .credentialSignedOut: .reasonCredentialSignedOut
        case .snapshotFailed: .reasonSnapshotFailed
        case .buildUnavailable: .reasonBuildUnavailable
        case .deployFailed: .reasonDeployFailed
        case .noImageTool: .reasonNoImageTool
        }
    }

    static func item(_ kind: NeedsYouItem) -> Self {
        switch kind {
        case .questionPassedOn: .itemQuestion
        case .approval: .itemApproval
        case .stoppedAction: .itemStoppedAction
        case .unconfirmedAction: .itemUnconfirmedAction
        case .pastRoundLimit: .itemPastLimit
        case .refusedForEveryAgent: .itemRefused
        case .checkPastRerunLimit: .itemCheckTooOften
        case .checkCouldNotRun: .itemCheckCouldNotRun
        case .accessRequest: .itemAccess
        case .taskBudgetReached: .itemTaskBudget
        case .projectBudgetReached: .itemProjectBudget
        case .accountSignedOut: .itemSignedOut
        case .tokenStopped: .itemTokenStopped
        case .limitWithNoResetTime: .itemLimitNoReset
        case .noReviewerEligible: .itemNoReviewer
        case .orchestratorOffline: .itemOrchestratorOffline
        case .agentTaskIncomplete: .itemAgentTaskIncomplete
        case .agentTasksAtLimit: .itemAgentTasksAtLimit
        case .agentRestartFailed: .itemAgentRestartFailed
        case .reclaimedTaskWaiting: .itemReclaimedTask
        case .agentMentionedYou: .itemAgentMentionedYou
        case .subscriptionPaymentFailed: .itemSubscription
        case .snapshotFailed: .itemSnapshotFailed
        case .buildUnavailable: .itemBuildUnavailable
        case .deployFailed: .itemDeployFailed
        case .appChangeFailed: .itemAppChangeFailed
        case .noImageTool: .itemNoImageTool
        case .waitCancelled: .itemWaitCancelled
        }
    }

    static func basis(_ basis: QuestionBasis) -> Self {
        switch basis {
        case .record: .basisRecord
        case .decision: .basisDecision
        case .owner: .basisOwner
        }
    }

    static func result(_ result: AnalyticsCheckResult) -> Self {
        switch result {
        case .passed: .resultPassed
        case .failed: .resultFailed
        case .notApplicable: .resultNotApplicable
        case .applied: .resultApplied
        case .error: .resultError
        case .withdrawn: .resultWithdrawn
        case .overridden: .resultLetThroughAfterTries
        case .unfinished: .resultUnfinished
        }
    }

    static func window(_ window: LimitWindow) -> Self {
        switch window {
        case .fiveHour: .windowFiveHour
        case .weekly: .windowWeekly
        case .perModel: .windowPerModel
        case .spend: .windowSpend
        }
    }

    static func job(_ kind: JobKind) -> Self {
        switch kind {
        case .ruleCheck: .jobRuleCheck
        case .question: .jobQuestion
        case .approval: .jobApproval
        case .contractDraft: .jobContractDraft
        case .proposeSolutions: .jobProposeSolutions
        }
    }

    static func work(_ work: AnalyticsWork) -> Self {
        switch work {
        case .building: .workBuilding
        case .reviewing: .workReviewing
        case .ruleCheck: .workRuleCheck
        case .question: .workQuestion
        case .approval: .workApproval
        case .contractDraft: .workContractDraft
        case .proposeSolutions: .jobProposeSolutions
        case .replying: .workReplying
        case .other: .workOther
        }
    }

    static func state(_ state: TaskState) -> Self {
        switch state {
        case .ideas: .stateIdeas
        case .backlog: .stateBacklog
        case .ready: .stateReady
        case .working: .stateWorking
        case .inReview: .stateInReview
        case .finishing: .stateFinishing
        case .done: .stateDone
        case .cancelled: .stateCancelled
        }
    }
}
