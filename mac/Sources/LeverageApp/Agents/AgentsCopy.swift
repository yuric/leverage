import Foundation
import LeverageKit

/// The owner-facing sentences of the Agents screen and the Connect sheet
/// (MA-10, MA-12, MA-30, Q-15). A sentence with a `{name}` in it is filled in
/// by `filled(_:)`. The words come from the mockup where it draws them.
enum AgentsCopy: OwnerFacingCopy {
    // The list.
    case loading, empty, emptyNeedsLogin, connect, addLogin
    case roleGeneral, roleBuilder, roleReviewer, rolePlanner, roleOrchestrator
    case roleLine, stateBuilding, stateRunning, stateConnectsOnItsOwn, statePaused, stateOff
    case stateNotConnectedYet, stateNotConnected, stateError, stateRestartPending, stateRestartFailed
    case runsOn, defaultModel, defaultEffort, effortNamed, on, off
    case lastAsked, neverAsked, lastSeen
    case chipRunning
    case start, stop, starting, stopping, remove, copied
    case startFailed, stopFailed
    // Pause, Resume and Change (HM-45, HM-51, HE-26, HE-27).
    case stateNotRunning, stateWaitingFor, chipNotRunning, pausedNote
    case pause, resume, change, pausing, resuming, pausedWord
    case changeTitle, changeNote, changeEnabledLabel, turnOffNote, turnOnNote, changeSave, changeSaving
    case removeTitle, removeMessage, removeConfirm, removeAddedAgents, removeWithAdded, cancel

    // The live floor.
    case agentGlobe, showAgentCard, showOnGlobe
    case noEnabledAgents, disabledAgents, agentActions, agentAction, effortUnavailable, effortNotReported
    case waitingOnYou, waitingForAnAccount, paused, stopped, notConnectedYet, notConnected
    case startingATask, doingAJob, reviewing, working, replyingInChat, idle
    case anAccount, accountReset, accountResetUnknown, checksRunning
    case ruleCheckJob, questionJob, approvalJob, contractDraftJob, solutionsJob
    case workElapsed, reviewElapsed, waitElapsed, criteriaPassed
    case nextBuildTask, noNextBuildTask, reportedSpend, reportedSpendToday, doneToday, stateCount
    case waitNeedsYou, moreItem, moreItems, openTask, openItem
    // Option A Agents floor.
    case addAgent, summaryOneAgent, summaryManyAgents, summaryWorking, summaryNeedsYou
    case floorNeedsYou, floorAccountWait, readyForNextTask, upNext, pausedShort, waitingToJoin
    case detailsToggle, externalPromptTag, openItemShort

    // The Connect sheet.
    case connectTitle, modeRunOnLogin, modeOwn, roleLabel, nameLabel, namePlaceholder, nameRequired
    // Option A 2-step Connect sheet.
    case addAgentTitle, startsAutomatically, externalPromptSub, stepPickAccount, stepPickTool, stepPickRole
    case defaultModelShort, roleGeneralDesc, roleBuilderDesc, roleReviewerDesc
    case advancedTitle, advancedDefaultSummary, advancedCustomSummary, autoNameHint, agentNameLabel, customRoleNote
    case useExternalPrompt, useLoginInstead, addAgentButton
    case loginLabel, noLogins, geminiHidden, providerLabel
    // A token that carries out work, offered with its model (ADR 0024 item 7).
    case loginOrTokenLabel, tokenChoice
    case modelLabel, effortLabel, clearEffort, promptModelHint, reportedModel, notReported, notOffered, needsNewerTool
    case permissionHeading, mayWork, mayDeliver, mayCreate, mayAddActions, mayAddActionsHelp, mayReadBoard,
        boardProjectsLabel, boardNoProjects, mayList, mayNothing, deliverOffNote
    case strengthLabel, strengthStandard, strengthStronger, strengthStrongest
    case connectionLabel, connectionMCP, connectionHTTP
    case notTestedForChecking
    case connectButton, connecting
    case copy
    case landingTitle, landingNote, landingLoading, landingRetry
    case done
    // Manage agents (FR-207), on by default and shown unless the server's kill switch is off, and Added by (FR-208).
    case manageAgentsLabel, manageAgentsNote, manageRolesLabel, manageRolesNote, manageCredentialsLabel, manageNoCredentials
    case manageProvidersLabel, manageProvidersNote, manageMostLabel, manageMostChoose, manageChooseNote, manageChooseRoleNote
    case manageLimitsLabel, manageLimitsDefault, manageLimitsChoose, manageDefaultsNote
    case addedBy

    var text: String {
        switch self {
        case .agentGlobe: "Agent globe"
        case .showAgentCard: "Show the card for {agent}"
        case .showOnGlobe: "Show {agent} on the globe"
        case .noEnabledAgents: "No agents are turned on."
        case .disabledAgents: "Turned-off agents"
        case .agentActions: "Actions for {agent}"
        case .agentAction: "{action} for {agent}"
        case .effortUnavailable: "Effort unavailable"
        case .effortNotReported: "Effort not reported yet"
        case .waitingOnYou: "Waiting on you"
        case .waitingForAnAccount: "Waiting for an account"
        case .paused: "Paused"
        case .stopped: "Stopped"
        case .notConnectedYet: "Not connected yet"
        case .notConnected: "Not connected"
        case .startingATask: "Starting a task"
        case .doingAJob: "Doing a job"
        case .reviewing: "Reviewing"
        case .working: "Working"
        case .replyingInChat: "Replying in chat"
        case .idle: "Idle"
        case .anAccount: "an account"
        case .accountReset: "{account} resets at {time}."
        case .accountResetUnknown: "No reset time is known for {account}."
        case .checksRunning: "Checks running"
        case .ruleCheckJob: "Checking a rule"
        case .questionJob: "Looking into a question"
        case .approvalJob: "Checking an action"
        case .contractDraftJob: "Drafting a task contract"
        case .solutionsJob: "Suggesting solutions"
        case .workElapsed: "On this task for {time}"
        case .reviewElapsed: "Reviewing for {time}"
        case .waitElapsed: "Waiting for {time}"
        case .criteriaPassed: "{passed} of {total} criteria passed"
        case .nextBuildTask: "Next build task"
        case .noNextBuildTask: "No task it can take now"
        case .reportedSpend: "Reported spend {amount}"
        case .reportedSpendToday: "Reported spend today {amount}"
        case .doneToday: "{count} done today"
        case .stateCount: "{count} {state}"
        case .waitNeedsYou: "This task needs your attention."
        case .moreItem: "1 more item needs you"
        case .moreItems: "{count} more items need you"
        case .openTask: "Open task"
        case .openItem: "Open in Needs you"
        case .addAgent: "Add agent"
        case .summaryOneAgent: "1 agent"
        case .summaryManyAgents: "{count} agents"
        case .summaryWorking: "{count} working"
        case .summaryNeedsYou: "{count} needs you"
        case .floorNeedsYou: "Needs you"
        case .floorAccountWait: "Account wait"
        case .readyForNextTask: "Ready for the next task"
        case .upNext: "Up next: {task}"
        case .pausedShort: "Paused — takes no new tasks"
        case .waitingToJoin: "Waiting to join"
        case .detailsToggle: "Details"
        case .externalPromptTag: "External prompt"
        case .openItemShort: "Open item"
        case .loading: "Loading the agents…"
        case .empty: "No agents yet. Connect one to give it work."
        case .emptyNeedsLogin: "No login has been added yet, so an agent has nothing to run on."
        case .connect: "Connect agent"
        case .addLogin: "Add a login"
        case .roleGeneral: "General"
        case .roleBuilder: "Builder"
        case .roleReviewer: "Reviewer"
        case .rolePlanner: "Planner"
        case .roleOrchestrator: "Orchestrator"
        case .roleLine: "{role}. {state}"
        case .stateBuilding: "Building {task}."
        case .stateRunning: "Running. Waiting for work."
        case .stateConnectsOnItsOwn: "Connected by prompt."
        case .stateNotConnectedYet: "Not connected yet."
        case .stateNotConnected: "Not connected."
        case .stateError: "Stopped unexpectedly."
        case .stateRestartPending: "Stopped unexpectedly. Leverage will start it again."
        case .stateRestartFailed: "Stopped unexpectedly. It needs you."
        case .statePaused: "Paused."
        case .stateOff: "Off."
        case .runsOn: "Runs on {login}."
        case .defaultModel: "The tool's default"
        case .defaultEffort: "Default effort"
        case .effortNamed: "{effort} effort"
        case .on: "On"
        case .off: "Off"
        case .lastAsked: "Last asked for work {when}."
        case .neverAsked: "Has not asked for work yet."
        case .lastSeen: "Last seen {when}."
        case .chipRunning: "Running"
        case .start: "Start"
        case .stop: "Stop"
        case .starting: "Starting…"
        case .stopping: "Stopping…"
        case .remove: "Remove"
        case .copied: "Copied"
        case .startFailed: "{name} could not start. Check its login or token in Credentials."
        case .stopFailed: "{name} did not stop. Try again."
        case .stateNotRunning: "Not running."
        case .stateWaitingFor: "Waiting for {account}."
        case .chipNotRunning: "Not running"
        case .pausedNote:
            "Pausing does not stop its run. It takes no new work, and a task it is on waits. If the pause lasts longer than the agent's time on the task, the task goes back to waiting for any agent."
        case .pause: "Pause"
        case .resume: "Resume"
        case .change: "Change"
        case .pausing: "Pausing…"
        case .resuming: "Resuming…"
        case .pausedWord: "Paused"
        case .changeTitle: "Change {name}"
        case .changeNote: "Changes apply the next time the agent starts a run."
        case .changeEnabledLabel: "Turned on"
        case .turnOffNote: "Turning it off stops its run and sends any task it is building back to waiting."
        case .turnOnNote: "Turning it on does not start it. Choose Start from its menu."
        case .changeSave: "Save"
        case .changeSaving: "Saving…"
        case .removeTitle: "Remove {name}?"
        case .removeMessage: "Its token stops working at once, and anything it is working on goes back to waiting."
        case .removeConfirm: "Remove"
        case .removeAddedAgents: "It added {names}. They stay unless you remove them too."
        case .removeWithAdded: "Remove it and the agents it added"
        case .cancel: "Cancel"

        case .connectTitle: "Connect agent"
        case .addAgentTitle: "Add an agent"
        case .startsAutomatically: "Starts automatically"
        case .externalPromptSub: "External prompt · MCP or HTTP"
        case .stepPickAccount: "1. Which account should it run on?"
        case .stepPickTool: "1. Which tool and connection?"
        case .stepPickRole: "2. What should it do?"
        case .defaultModelShort: "Default model"
        case .roleGeneralDesc: "Builds, reviews & plans"
        case .roleBuilderDesc: "Focuses on building tasks"
        case .roleReviewerDesc: "Checks finished work"
        case .advancedTitle: "Advanced"
        case .advancedDefaultSummary: "Default model · Auto permissions"
        case .advancedCustomSummary: "Custom settings active"
        case .autoNameHint: "Auto"
        case .agentNameLabel: "Agent name"
        case .customRoleNote: "Using {role} (in Advanced)"
        case .useExternalPrompt: "Use an external prompt instead"
        case .useLoginInstead: "Run on a login instead"
        case .addAgentButton: "Add agent"
        case .modeRunOnLogin: "Native: run on my login"
        case .modeOwn: "Prompt: paste into any agent"
        case .roleLabel: "What it does"
        case .nameLabel: "Name"
        case .namePlaceholder: "Claude, Personal"
        case .nameRequired: "Give it a name."
        case .loginLabel: "Login"
        case .loginOrTokenLabel: "Login or token"
        case .tokenChoice: "{account} · {model}"
        case .noLogins: "A Native agent runs on one of your logins. Add a login first, then connect the agent."
        case .geminiHidden: "Gemini logins can't review yet, so they are not listed."
        case .providerLabel: "Which tool is it?"
        case .notTestedForChecking: "Not tested for checking tasks."
        case .modelLabel: "Model"
        case .effortLabel: "Effort"
        case .clearEffort: "Use default effort"
        case .promptModelHint: "The agent tells Leverage its model when it joins."
        case .reportedModel: "Reported by the agent: {settings}"
        case .notReported: "Not reported yet"
        case .notOffered: "{value} (not offered now)"
        case .needsNewerTool: "{value} (needs {tool} {version} or newer)"
        case .permissionHeading: "What this agent may do"
        case .mayWork: "Work on tasks"
        case .mayDeliver: "Deliver tasks"
        case .mayCreate: "Create tasks"
        case .mayAddActions: "Add outward actions"
        case .mayAddActionsHelp:
            "Lets this agent name Publish and Send actions in the tasks it adds. You approve each one yourself."
        case .mayReadBoard: "Read the board"
        case .boardProjectsLabel: "Projects it may read"
        case .boardNoProjects: "There are no projects yet."
        case .mayList: "May: {permissions}"
        case .mayNothing: "nothing"
        case .deliverOffNote: "It gives back the task it is working on."
        case .strengthLabel: "How strong is its model"
        case .strengthStandard: "Standard"
        case .strengthStronger: "Stronger"
        case .strengthStrongest: "Strongest"
        case .connectionLabel: "How it connects"
        case .connectionMCP: "Through MCP"
        case .connectionHTTP: "By HTTP calls"
        case .connectButton: "Connect"
        case .connecting: "Connecting…"
        case .copy: "Copy"
        case .landingTitle: "Landing prompt"
        case .landingNote: "Paste this into the agent. The prompt contains the agent’s token."
        case .landingLoading: "Getting the landing prompt…"
        case .landingRetry: "Try again"
        case .done: "Done"
        case .manageAgentsLabel: "Manage agents"
        case .manageAgentsNote: "May connect, change, pause, resume and remove agents, within the limits below."
        case .manageRolesLabel: "Agents it adds"
        case .manageRolesNote: "Whatever their role, they only build. They never review, check, answer or approve."
        case .manageCredentialsLabel: "Logins and tokens it may put an agent on"
        case .manageNoCredentials: "No login or token that runs work is added yet."
        case .manageProvidersLabel: "Tools an agent that connects on its own may name"
        case .manageProvidersNote: "Pick none and it adds no agent that connects on its own."
        case .manageMostLabel: "Most agents at once"
        case .manageMostChoose: "Choose a number"
        case .manageChooseNote: "Choose the most agents it may have at once."
        case .manageChooseRoleNote: "Choose at least one role."
        case .manageLimitsLabel: "Limits"
        case .manageLimitsDefault: "Default"
        case .manageLimitsChoose: "Choose my own"
        case .manageDefaultsNote:
            "Builder or General agents, on the logins and tokens this agent may use itself, or connecting on their own with any tool. At most 3 at once. They only build."
        case .addedBy: "Added by {name}"
        }
    }

    static func connection(_ way: LandingPromptConnection) -> AgentsCopy {
        switch way {
        case .mcp: .connectionMCP
        case .http: .connectionHTTP
        }
    }

    /// The sentence for a role.
    static func role(_ role: SeatRole) -> AgentsCopy {
        switch role {
        case .general: .roleGeneral
        case .builder: .roleBuilder
        case .reviewer: .roleReviewer
        case .planner: .rolePlanner
        case .orchestrator: .roleOrchestrator
        }
    }

    static func roleDescription(_ role: SeatRole) -> Self? {
        switch role {
        case .general: .roleGeneralDesc
        case .builder: .roleBuilderDesc
        case .reviewer: .roleReviewerDesc
        case .planner, .orchestrator: nil
        }
    }

    static func summaryAgentCount(_ count: Int) -> String {
        count == 1 ? summaryOneAgent.text : summaryManyAgents.filled(["count": String(count)])
    }

    static func summaryWorkingCount(_ count: Int) -> String {
        summaryWorking.filled(["count": String(count)])
    }

    static func summaryNeedsYouCount(_ count: Int) -> String {
        summaryNeedsYou.filled(["count": String(count)])
    }

    static func upNext(_ task: String) -> String {
        upNext.filled(["task": task])
    }

    static func customRoleNote(_ role: SeatRole) -> String {
        customRoleNote.filled(["role": Self.role(role).text])
    }

    static func state(_ state: FloorState) -> Self {
        switch state {
        case .waitingOnYou: .waitingOnYou
        case .waitingForAnAccount: .waitingForAnAccount
        case .paused: .paused
        case .stopped: .stopped
        case .notConnectedYet: .notConnectedYet
        case .notConnected: .notConnected
        case .startingATask: .startingATask
        case .doingAJob: .doingAJob
        case .reviewing: .reviewing
        case .working: .working
        case .replyingInChat: .replyingInChat
        case .idle: .idle
        }
    }

    static func job(_ kind: JobKind) -> Self {
        switch kind {
        case .ruleCheck: .ruleCheckJob
        case .question: .questionJob
        case .approval: .approvalJob
        case .contractDraft: .contractDraftJob
        case .proposeSolutions: .solutionsJob
        }
    }

    static func dollars(_ amount: Decimal) -> String {
        amount.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
    }
}

/// The three strengths the owner can choose (AP-24).
enum AgentStrength: Int, CaseIterable {
    case standard = 1
    case stronger = 2
    case strongest = 3

    var copy: AgentsCopy {
        switch self {
        case .standard: .strengthStandard
        case .stronger: .strengthStronger
        case .strongest: .strengthStrongest
        }
    }
}
