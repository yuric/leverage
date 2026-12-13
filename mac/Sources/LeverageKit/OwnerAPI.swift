import Foundation

/// The owner's calls, one method per served operation. The
/// app's view models take `any OwnerAPI`: `OwnerClient` sends them over
/// HTTP, and LeverageTestSupport's `FakeOwnerAPI` answers them in memory.
///
/// Every command takes its `IdempotencyKey`: a new one per command, and the
/// same one when the same command is sent again (Retry, MA-16).
public protocol OwnerAPI: Sendable {
    /// The same client, sending only while `gate` is open (`SessionGate`).
    /// A client that sends nothing over HTTP answers itself.
    func sending(while gate: SessionGate) -> any OwnerAPI

    // Setup and sign-in (public, then the owner's session).

    /// `get_setup_state`: whether an owner exists (no sign-in).
    func setupState() async throws -> SetupState
    /// `create_owner`: the workspace, the owner and a session, once (no sign-in).
    func createOwner(_ request: SignInRequest, key: IdempotencyKey) async throws -> CommandOutcome<OwnerSessionAnswer>
    /// `sign_in_owner`: a new session.
    func signIn(_ request: SignInRequest, key: IdempotencyKey) async throws -> CommandOutcome<OwnerSessionAnswer>
    /// `sign_out_owner`: ends this session.
    func signOut(key: IdempotencyKey) async throws -> PlainOutcome
    /// `get_owner_identity`: the signed-in owner's identity.
    func ownerIdentity() async throws -> OwnerSessionIdentity
    /// `get_owner_command`: a command's outcome by its key.
    func command(key: IdempotencyKey) async throws -> PlainOutcome

    // Reads.

    /// `list_events`: events after `afterSeq`; with `wait`, a long poll.
    func events(afterSeq: Int, limit: Int?, wait: Int?) async throws -> EventsPage
    /// `get_imaginarium_catalog`.
    func imaginariumCatalog() async throws -> ImaginariumCatalog
    /// `get_workspace_export`.
    func workspaceExport() async throws -> WorkspaceExport
    /// `search_workspace`: up to twenty titled destinations in this workspace.
    func searchWorkspace(query: String) async throws -> WorkspaceSearch
    /// `get_board`.
    func board() async throws -> Board
    /// `get_task`.
    func task(id: UUID) async throws -> TaskPage
    /// `get_owner_task_run_transcript`: one run's transcript, in order.
    func taskRunTranscript(taskID: UUID, runID: UUID) async throws -> TaskRunTranscript
    /// `list_seats`.
    func seats() async throws -> SeatsList
    /// `get_agent_floor` with midnight in the Mac's current time zone.
    func agentFloor(since: Date) async throws -> AgentFloor
    /// `list_credentials`.
    func credentials() async throws -> CredentialsList
    /// `get_system_health`.
    func systemHealth() async throws -> SystemHealth
    /// `get_helper_request`: with `wait` and `changedAfter`, answers when
    /// the request changed after that time or when the wait runs out.
    func helperRequest(id: UUID, wait: Int?, changedAfter: Date?) async throws -> HelperRequestStatus
    /// `list_inbox`: the open Needs you items whose `inbox.opened` is after
    /// `afterSeq`; with `wait`, a long poll that answers when one opens.
    func submitSolution(_ command: InboxSolutionCommand, key: IdempotencyKey) async throws -> PlainOutcome
    func inboxNavigation(_ binding: SolutionBinding) async throws -> InboxNavigation

    func listInbox(afterSeq: Int?, wait: Int?) async throws -> InboxPage

    // Labels and views.

    func labels() async throws -> LabelsList
    func createLabel(_ request: LabelRequest, key: IdempotencyKey) async throws -> CommandOutcome<LabelCreated>
    func changeLabel(id: UUID, _ request: LabelRequest, key: IdempotencyKey) async throws -> PlainOutcome
    func removeLabel(id: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    func setTaskLabels(taskID: UUID, labelIDs: [UUID], key: IdempotencyKey) async throws -> PlainOutcome
    func views() async throws -> ViewsList
    func viewTasks(id: UUID) async throws -> ViewTasks
    func saveView(_ request: SaveViewRequest, key: IdempotencyKey) async throws -> CommandOutcome<ViewSaved>
    func removeView(id: UUID, key: IdempotencyKey) async throws -> PlainOutcome

    // Chat and delegation.

    func ownerChat(before: UUID?) async throws -> OwnerChatPage
    func postChatMessage(_ request: PostChatMessageRequest, key: IdempotencyKey) async throws -> CommandOutcome<ChatPosted>
    func deleteChatMessage(messageID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    func withdrawMention(mentionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    func askMentionAgain(mentionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    func replyToAgentMention(mentionID: UUID, text: String, binding: SolutionBinding?, key: IdempotencyKey) async throws
        -> PlainOutcome
    func dismissAgentMention(mentionID: UUID, binding: SolutionBinding?, key: IdempotencyKey) async throws -> PlainOutcome
    func setDelegate(taskID: UUID, seatID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    func clearDelegate(taskID: UUID, key: IdempotencyKey) async throws -> PlainOutcome

    // Tasks.

    /// `add_task`.
    func addTask(_ request: AddTaskRequest, key: IdempotencyKey) async throws -> CommandOutcome<TaskCreatedResult>
    /// `complete_contract`.
    func completeContract(taskID: UUID, _ request: CompleteContractRequest, key: IdempotencyKey) async throws
        -> PlainOutcome
    /// `cancel_task`.
    func cancelTask(taskID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `allow_another_round`.
    func allowAnotherRound(taskID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `promote_task`: an idea moves to Backlog (HM-45: "Move to Backlog").
    func promoteTask(taskID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `edit_contract`: the form's values sent again (HM-49).
    func editContract(taskID: UUID, _ request: CompleteContractRequest, key: IdempotencyKey) async throws
        -> PlainOutcome
    /// `hold_task`: "Pause this task" (HM-45).
    func holdTask(taskID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `resume_task`: "Continue this task" (HM-45).
    func resumeTask(taskID: UUID, key: IdempotencyKey) async throws -> PlainOutcome

    // Seats.

    /// `connect_seat`: returns the ID of the connected seat.
    func connectSeat(_ request: ConnectSeatRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<SeatConnected>
    /// `issue_landing_prompt`: returns the token and prompt text on the first answer for this key.
    func issueLandingPrompt(seatID: UUID, connection: LandingPromptConnection, key: IdempotencyKey) async throws
        -> CommandOutcome<LandingPromptIssuedAnswer>
    /// `start_seat`; the result's `helperRequestID` is the request to follow.
    func startSeat(seatID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `stop_seat`.
    func stopSeat(seatID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `remove_seat`.
    func removeSeat(seatID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `pause_seat`.
    func pauseSeat(seatID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `resume_seat`.
    func resumeSeat(seatID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `change_seat`: only the fields the request sets change (HM-51).
    func changeSeat(seatID: UUID, _ request: ChangeSeatRequest, key: IdempotencyKey) async throws
        -> PlainOutcome

    // The helper and credentials.

    /// `issue_helper_token`.
    func issueHelperToken(name: String, key: IdempotencyKey) async throws -> CommandOutcome<HelperTokenAnswer>
    /// `add_credential`.
    func addCredential(_ request: AddCredentialRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<AddCredentialResult>
    /// `verify_credential`; the result's `helperRequestID` is the request to follow.
    func verifyCredential(credentialID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `rename_credential`.
    func renameCredential(credentialID: UUID, _ request: RenameCredentialRequest, key: IdempotencyKey)
        async throws -> PlainOutcome
    /// `remove_credential`.
    func removePendingLogin(credentialID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    func removeCredential(credentialID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `refresh_usage`: the helper requests that will read the current usage.
    func refreshUsage(key: IdempotencyKey) async throws -> CommandOutcome<QueuedRequests>
    /// `verify_all_credentials`: the helper requests for verifying all added credentials.
    func verifyAllCredentials(key: IdempotencyKey) async throws -> CommandOutcome<QueuedRequests>
    /// `reorder_credentials`.
    func reorderCredentials(_ request: ReorderCredentialsRequest, key: IdempotencyKey) async throws -> PlainOutcome
    /// `sign_in_again`; the result's `helperRequestID` is the request to
    /// follow (HE-36). Refused for anything but an added login.
    func signInAgain(credentialID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `install_tool`, after the owner confirmed.
    func installTool(provider: Provider, previousRequestID: UUID?, key: IdempotencyKey) async throws -> PlainOutcome
    /// `set_spend_ceiling`: an API token's per-run spend ceiling, in US
    /// dollars as a decimal string. It writes `credential.ceiling_changed`
    /// (FR-077, ADR 0024 item 17).
    func setSpendCeiling(credentialID: UUID, ceiling: String, key: IdempotencyKey) async throws -> PlainOutcome

    // Rules and their checks (milestone 4).

    /// `list_rules`: the rules with their current versions, in order.
    func listRules() async throws -> RulesList
    /// `add_rule`: a custom rule.
    func addRule(_ request: AddRuleRequest, key: IdempotencyKey) async throws -> PlainOutcome
    /// `save_rule`: a new immutable version.
    func saveRule(ruleID: UUID, _ request: SaveRuleRequest, key: IdempotencyKey) async throws -> PlainOutcome
    /// `enable_rule`.
    func enableRule(ruleID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `disable_rule`: also withdraws the rule's checks in flight.
    func disableRule(ruleID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `revert_rule`: a shipped rule's own fields, as a new version.
    func revertRule(ruleID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `remove_rule`: a custom rule only.
    func removeRule(ruleID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `rerun_check`: "Run it again".
    func rerunCheck(checkID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `override_check`: "Let it through once", with the owner's reason.
    func overrideCheck(checkID: UUID, _ request: OverrideCheckRequest, key: IdempotencyKey) async throws
        -> PlainOutcome
    /// `draft_contract`: "Draft the details"; the result is the planner job
    /// it queued.
    func draftContract(taskID: UUID, key: IdempotencyKey) async throws -> CommandOutcome<DraftContractResult>

    // Questions and approvals, projects, and workspace settings.

    /// `list_decisions`.
    func listDecisions() async throws -> DecisionsList
    /// `list_projects`.
    func listProjects() async throws -> ProjectsList
    /// `create_project`.
    func createProject(_ request: CreateProjectRequest, key: IdempotencyKey) async throws -> PlainOutcome
    /// `edit_brief`.
    func editBrief(projectID: UUID, _ request: EditBriefRequest, key: IdempotencyKey) async throws -> PlainOutcome
    /// `pause_project`.
    func pauseProject(projectID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `resume_project`.
    func resumeProject(projectID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `delete_project_content`.
    func deleteProjectContent(projectID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `set_project_build_commands`.
    func setProjectBuildCommands(
        projectID: UUID, _ request: SetProjectBuildCommandsRequest, key: IdempotencyKey
    ) async throws -> PlainOutcome
    /// `change_budget`.
    func changeBudget(projectID: UUID, _ request: ChangeBudgetRequest, key: IdempotencyKey) async throws
        -> PlainOutcome
    /// `change_task_priority`.
    func changeTaskPriority(taskID: UUID, _ request: ChangeTaskPriorityRequest, key: IdempotencyKey) async throws
        -> PlainOutcome
    /// `change_task_project`.
    func changeTaskProject(taskID: UUID, _ request: ChangeTaskProjectRequest, key: IdempotencyKey) async throws
        -> PlainOutcome
    /// `change_task_cap`.
    func changeTaskCap(taskID: UUID, _ request: ChangeTaskCapRequest, key: IdempotencyKey) async throws
        -> PlainOutcome
    /// `return_for_rework`.
    func returnForRework(taskID: UUID, _ request: ReturnForReworkRequest, key: IdempotencyKey) async throws
        -> PlainOutcome
    /// `offer_task_again`.
    func updateTag(taskID: UUID, _ action: OwnerTagAction, key: IdempotencyKey) async throws -> PlainOutcome

    func offerTaskAgain(taskID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `remove_wait`: removes the task's Wait tags that name cancelled tasks (FR-224).
    func removeWait(taskID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `grant_access`.
    func grantAccess(taskID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `delete_task_content`.
    func deleteTaskContent(taskID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `add_task_comment`.
    func addComment(taskID: UUID, _ request: AddCommentRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<AddCommentResult>
    /// `answer_question`.
    func answerQuestion(questionID: UUID, _ request: AnswerQuestionRequest, key: IdempotencyKey) async throws
        -> PlainOutcome
    /// `overturn_answer`.
    func overturnAnswer(questionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `approve_action`.
    func approveAction(actionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `stop_action`.
    func stopAction(actionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `waive_action`.
    func waiveAction(actionID: UUID, liveAppRevision: Int?, key: IdempotencyKey) async throws -> PlainOutcome
    /// `mark_action_done`.
    func markActionDone(actionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `overturn_approval`.
    func overturnApproval(actionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `retry_snapshot`: the id is the task (FR-173).
    func retrySnapshot(taskID: UUID, liveAppRevision: Int?, key: IdempotencyKey) async throws -> PlainOutcome
    /// `retry_build`: the id is the Deploy a live app (FR-175).
    func retryBuild(actionID: UUID, liveAppRevision: Int?, key: IdempotencyKey) async throws -> PlainOutcome
    /// `retry_deploy`: the same digest under the same approval (FR-180).
    func retryDeploy(actionID: UUID, liveAppRevision: Int?, key: IdempotencyKey) async throws -> PlainOutcome
    /// `set_app_share`: Share on or off on a live app (FR-187).
    func setAppShare(actionID: UUID, shared: Bool, liveAppRevision: Int?, key: IdempotencyKey) async throws
        -> PlainOutcome
    /// `remove_app`: takes the app, its database and its images down (FR-187).
    func removeApp(actionID: UUID, liveAppRevision: Int?, key: IdempotencyKey) async throws -> PlainOutcome
    /// `rename_app`: gives a live app a new name from `prefix`; the hosting
    /// service adds four random characters (FR-205, HA-28).
    func renameApp(actionID: UUID, prefix: String, liveAppRevision: Int?, key: IdempotencyKey) async throws
        -> PlainOutcome
    /// `read_app_name`: asks the helper to read a live app's name, after the
    /// card read an address other than the one recorded (FR-205).
    func readAppName(actionID: UUID, liveAppRevision: Int?, key: IdempotencyKey) async throws -> PlainOutcome
    /// `change_workspace_settings`.
    func changeWorkspaceSettings(_ request: ChangeWorkspaceSettingsRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<WorkspaceSettings>
    /// `get_workspace_settings`.
    func workspaceSettings() async throws -> WorkspaceSettings

    // Analytics (milestone 7).

    /// `get_analytics`: the Analytics figures for a period, cut in whole days
    /// of `timeZone` (an IANA name), under the project filter (FR-155, FR-168).
    /// It writes nothing.
    func analytics(period: AnalyticsPeriod, timeZone: String, project: AnalyticsProjectFilter) async throws
        -> Analytics
    /// `get_analytics` with `figure`: every task behind one count, under the
    /// same period and filter (FR-169). `value` narrows the figures that take one.
    func analyticsTasks(
        figure: AnalyticsFigure, value: String?, period: AnalyticsPeriod, timeZone: String,
        project: AnalyticsProjectFilter
    ) async throws -> AnalyticsTaskList
}

extension OwnerAPI {
    public func sending(while gate: SessionGate) -> any OwnerAPI { self }

    public func installTool(provider: Provider, key: IdempotencyKey) async throws -> PlainOutcome {
        try await installTool(provider: provider, previousRequestID: nil, key: key)
    }

    /// `issueHelperToken` for the app services (`HelperTokenIssuing`): the
    /// token from the first answer, nil from a repeated one; a refused or
    /// pending command throws.
    public func issueHelperToken(name: String, idempotencyKey: String) async throws -> String? {
        guard let key = IdempotencyKey(idempotencyKey) else {
            throw LeverageClientError.invalidKey(idempotencyKey)
        }
        switch try await issueHelperToken(name: name, key: key).completedResult() {
        case .shown(let issued): return issued.helperToken
        case .repeated, nil: return nil
        }
    }
}

/// The Live app card's commands without the card's revision, as every
/// caller other than the card sends them: checked against the state now.
public extension OwnerAPI {
    func waiveAction(actionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await waiveAction(actionID: actionID, liveAppRevision: nil, key: key)
    }

    func retrySnapshot(taskID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await retrySnapshot(taskID: taskID, liveAppRevision: nil, key: key)
    }

    func retryBuild(actionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await retryBuild(actionID: actionID, liveAppRevision: nil, key: key)
    }

    func retryDeploy(actionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await retryDeploy(actionID: actionID, liveAppRevision: nil, key: key)
    }

    func setAppShare(actionID: UUID, shared: Bool, key: IdempotencyKey) async throws -> PlainOutcome {
        try await setAppShare(actionID: actionID, shared: shared, liveAppRevision: nil, key: key)
    }

    func removeApp(actionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await removeApp(actionID: actionID, liveAppRevision: nil, key: key)
    }
}
