import Foundation

/// A seat's calls, one method per served operation. The runner
/// takes `any AgentAPI`: `AgentClient` sends them over HTTP with the seat's
/// token, and LeverageTestSupport's `FakeAgentAPI` answers them in memory.
public protocol AgentAPI: Sendable {
    /// `get_join`: instructions for the selected connection.
    func join(connection: LandingPromptConnection) async throws -> JoinInstructions

    /// `get_next`: the first true item; with `wait`, a long poll.
    func next(wait: Int?) async throws -> NextItem
    /// `get_command`: a command's outcome by its key.
    func command(key: IdempotencyKey) async throws -> PlainOutcome

    /// `report_model`: records the model and effort a Prompt seat reports.
    func reportModel(_ request: ReportModelRequest, key: IdempotencyKey) async throws -> CommandOutcome<ReportedModel>
    /// `create_task`: adds a task and completes its contract.
    func createTask(_ request: CreateTaskRequest, key: IdempotencyKey) async throws -> CommandOutcome<AgentTaskCreated>

    // Chat and mention attempts (FR-125 to FR-132 and FR-154).

    func chat(before: UUID?) async throws -> ChatPage
    func startMention(mentionID: UUID, key: IdempotencyKey) async throws -> CommandOutcome<MentionStartResult>
    func mention(mentionID: UUID, attemptID: UUID) async throws -> MentionMaterial
    func replyToMention(mentionID: UUID, _ request: MentionReplyRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<MentionReplyResult>
    func reportMentionCost(mentionID: UUID, _ request: MentionCostRequest, key: IdempotencyKey) async throws -> PlainOutcome
    /// `fail_mention`: ends the open attempt at once when its run failed or returned nothing to post.
    func failMention(mentionID: UUID, _ request: MentionFailRequest, key: IdempotencyKey) async throws -> PlainOutcome

    // Building.

    /// `claim_next_task`.
    func claimNextTask(key: IdempotencyKey) async throws -> CommandOutcome<TaskClaim>
    /// `get_task_briefing`.
    func taskBriefing(taskID: UUID) async throws -> BriefingResponse
    /// `acknowledge_task_briefing`.
    func acknowledgeTaskBriefing(taskID: UUID, briefingHash: String, key: IdempotencyKey) async throws
        -> PlainOutcome
    /// `heartbeat_task`.
    func heartbeatTask(taskID: UUID, key: IdempotencyKey) async throws -> CommandOutcome<HeartbeatResult>
    /// `start_criterion`.
    func startCriterion(taskID: UUID, criterionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `pass_criterion`.
    func passCriterion(taskID: UUID, criterionID: UUID, evidence: EvidenceInput, key: IdempotencyKey)
        async throws -> PlainOutcome
    /// `submit_task`.
    func submitTask(taskID: UUID, _ request: SubmitTaskRequest, key: IdempotencyKey) async throws -> PlainOutcome
    /// `release_task`, with a reason a seat may choose.
    func updateTag(taskID: UUID, tagID: UUID, _ action: HolderTagAction, key: IdempotencyKey) async throws -> PlainOutcome

    func releaseTask(taskID: UUID, reason: ReleaseReason, key: IdempotencyKey) async throws -> PlainOutcome

    // Run transcripts (FR-199 to FR-203).

    /// `get_task_runs`: the task's runs, oldest first, with their
    /// transcript paths.
    func taskRuns(taskID: UUID) async throws -> TaskRunsResponse
    /// `get_task_run_transcript`: one run's transcript.
    func taskRunTranscript(taskID: UUID, runID: UUID) async throws -> TaskRunTranscript
    /// `record_transcript`: adds entries to the transcript of the seat's
    /// current run on the task.
    func recordTranscript(taskID: UUID, _ request: RecordTranscriptRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<RecordTranscriptResult>

    // Reviewing.

    /// `claim_next_review`.
    func claimNextReview(key: IdempotencyKey) async throws -> CommandOutcome<ReviewClaim>
    /// `get_review_briefing`.
    func reviewBriefing(reviewID: UUID) async throws -> BriefingResponse
    /// `acknowledge_review_briefing`.
    func acknowledgeReviewBriefing(reviewID: UUID, briefingHash: String, key: IdempotencyKey) async throws
        -> PlainOutcome
    /// `heartbeat_review`.
    func heartbeatReview(reviewID: UUID, key: IdempotencyKey) async throws -> CommandOutcome<HeartbeatResult>
    /// `release_review`.
    func releaseReview(reviewID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `give_verdict`.
    func giveVerdict(reviewID: UUID, _ request: GiveVerdictRequest, key: IdempotencyKey) async throws
        -> PlainOutcome

    // Jobs: a planner's contract drafts and an orchestrator's rule checks
    // (milestone 4).

    /// `claim_next_job`: the next job; a seat that already holds one gets
    /// that one again (RD-35, RD-40).
    func claimNextJob(key: IdempotencyKey) async throws -> CommandOutcome<JobClaim>
    /// `submit_job_result`: the result in the shape of the job's kind.
    func submitJobResult(jobID: UUID, _ request: JobResultRequest, key: IdempotencyKey) async throws
        -> PlainOutcome

    // Questions, access, cost and outward actions.

    /// `add_comment`.
    func addComment(taskID: UUID, _ request: AddCommentRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<AddCommentResult>
    /// `ask_question`.
    func askQuestion(taskID: UUID, _ request: AskQuestionRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<AskQuestionResult>
    /// `get_question`.
    func getQuestion(taskID: UUID, questionID: UUID) async throws -> Question
    /// `request_access`.
    func requestAccess(taskID: UUID, _ request: RequestAccessRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<AccessRequested>
    /// Reads the saved access responses for the agent that asked.
    func getAccessResponse(taskID: UUID, requestID: UUID) async throws -> AccessRequest
    /// Replaces every capability this agent has declared.
    func declareCapabilities(_ request: CapabilityDeclaration, key: IdempotencyKey) async throws -> PlainOutcome
    /// `report_cost`.
    func reportCost(taskID: UUID, _ request: ReportCostRequest, key: IdempotencyKey) async throws -> PlainOutcome
    /// `start_action`.
    func startAction(taskID: UUID, actionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
    /// `start_action` with the builder's evidence of a condition (FR-212).
    func startAction(taskID: UUID, actionID: UUID, evidence: OutwardAction.StartEvidence, key: IdempotencyKey)
        async throws -> PlainOutcome
    /// `report_action_done`.
    func reportActionDone(taskID: UUID, actionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome
}

extension AgentAPI {
    /// Clients without evidence support must never start the action without it.
    public func startAction(taskID: UUID, actionID: UUID, evidence: OutwardAction.StartEvidence, key: IdempotencyKey)
        async throws -> PlainOutcome {
        throw LeverageClientError.unsupportedOperation(.startAction)
    }

    public func chat(before: UUID?) async throws -> ChatPage {
        throw LeverageClientError.unsupportedOperation(.getChat)
    }

    public func startMention(mentionID: UUID, key: IdempotencyKey) async throws -> CommandOutcome<MentionStartResult> {
        throw LeverageClientError.unsupportedOperation(.startMention)
    }

    public func mention(mentionID: UUID, attemptID: UUID) async throws -> MentionMaterial {
        throw LeverageClientError.unsupportedOperation(.getMention)
    }

    public func replyToMention(mentionID: UUID, _ request: MentionReplyRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<MentionReplyResult> {
        throw LeverageClientError.unsupportedOperation(.replyToMention)
    }

    public func reportMentionCost(mentionID: UUID, _ request: MentionCostRequest, key: IdempotencyKey) async throws
        -> PlainOutcome {
        throw LeverageClientError.unsupportedOperation(.reportMentionCost)
    }

    public func failMention(mentionID: UUID, _ request: MentionFailRequest, key: IdempotencyKey) async throws
        -> PlainOutcome {
        throw LeverageClientError.unsupportedOperation(.failMention)
    }

    public func getAccessResponse(taskID: UUID, requestID: UUID) async throws -> AccessRequest {
        throw LeverageClientError.unsupportedOperation(.getAccessResponse)
    }

    public func taskRuns(taskID: UUID) async throws -> TaskRunsResponse {
        throw LeverageClientError.unsupportedOperation(.getTaskRuns)
    }

    public func taskRunTranscript(taskID: UUID, runID: UUID) async throws -> TaskRunTranscript {
        throw LeverageClientError.unsupportedOperation(.getTaskRunTranscript)
    }

    public func recordTranscript(taskID: UUID, _ request: RecordTranscriptRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<RecordTranscriptResult> {
        throw LeverageClientError.unsupportedOperation(.recordTranscript)
    }

    public func declareCapabilities(_ request: CapabilityDeclaration, key: IdempotencyKey) async throws -> PlainOutcome {
        throw LeverageClientError.unsupportedOperation(.declareCapabilities)
    }

    public func addComment(taskID: UUID, _ request: AddCommentRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<AddCommentResult> {
        throw LeverageClientError.unsupportedOperation(.addComment)
    }

    public func join() async throws -> JoinInstructions {
        try await join(connection: .http)
    }

    /// A conformer that has no server can leave join unsupported.
    public func join(connection: LandingPromptConnection) async throws -> JoinInstructions {
        throw LeverageClientError.unsupportedOperation(.getJoin)
    }

    public func reportModel(
        _ request: ReportModelRequest, key: IdempotencyKey
    ) async throws -> CommandOutcome<ReportedModel> {
        throw LeverageClientError.unsupportedOperation(.reportModel)
    }

    public func createTask(
        _ request: CreateTaskRequest, key: IdempotencyKey
    ) async throws -> CommandOutcome<AgentTaskCreated> {
        throw LeverageClientError.unsupportedOperation(.createTask)
    }

}
