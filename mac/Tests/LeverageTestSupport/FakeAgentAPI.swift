import Foundation
import LeverageKit

/// An in-memory `AgentAPI` for the runner's tests. The test scripts the
/// answers it needs (`script { $0.next = { _ in NextItem(kind: .none) } }`);
/// every other call throws `FakeAPIError.notScripted`. Every call is
/// recorded, in order, in `calls`.
public final class FakeAgentAPI: AgentAPI, @unchecked Sendable {
    public typealias TaskCommand = @Sendable (UUID, IdempotencyKey) async throws -> PlainOutcome

    public struct Answers: Sendable {
        public var join: @Sendable (LandingPromptConnection) async throws -> JoinInstructions = { _ in
            throw FakeAPIError.notScripted(.getJoin)
        }
        public var next: @Sendable (Int?) async throws -> NextItem = { _ in throw FakeAPIError.notScripted(.getNext) }
        public var command: @Sendable (IdempotencyKey) async throws -> PlainOutcome = { _ in
            throw FakeAPIError.notScripted(.getCommand)
        }
        public var chat: @Sendable (UUID?) async throws -> ChatPage = { _ in
            throw FakeAPIError.notScripted(.getChat)
        }
        public var startMention: @Sendable (UUID, IdempotencyKey) async throws -> CommandOutcome<MentionStartResult> = {
            _, _ in throw FakeAPIError.notScripted(.startMention)
        }
        public var mention: @Sendable (UUID, UUID) async throws -> MentionMaterial = { _, _ in
            throw FakeAPIError.notScripted(.getMention)
        }
        public var replyToMention: @Sendable (UUID, MentionReplyRequest, IdempotencyKey) async throws
            -> CommandOutcome<MentionReplyResult> = { _, _, _ in throw FakeAPIError.notScripted(.replyToMention) }
        public var reportMentionCost: @Sendable (UUID, MentionCostRequest, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.reportMentionCost) }
        public var failMention: @Sendable (UUID, MentionFailRequest, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.failMention) }
        public var createTask: @Sendable (CreateTaskRequest, IdempotencyKey) async throws
            -> CommandOutcome<AgentTaskCreated> = { _, _ in throw FakeAPIError.notScripted(.createTask) }
        public var claimNextTask: @Sendable (IdempotencyKey) async throws -> CommandOutcome<TaskClaim> = { _ in
            throw FakeAPIError.notScripted(.claimNextTask)
        }
        public var taskBriefing: @Sendable (UUID) async throws -> BriefingResponse = { _ in
            throw FakeAPIError.notScripted(.getTaskBriefing)
        }
        public var acknowledgeTaskBriefing: @Sendable (UUID, String, IdempotencyKey) async throws -> PlainOutcome = {
            _, _, _ in throw FakeAPIError.notScripted(.acknowledgeTaskBriefing)
        }
        public var heartbeatTask: @Sendable (UUID, IdempotencyKey) async throws -> CommandOutcome<HeartbeatResult> = {
            _, _ in throw FakeAPIError.notScripted(.heartbeatTask)
        }
        public var startCriterion: @Sendable (UUID, UUID, IdempotencyKey) async throws -> PlainOutcome = { _, _, _ in
            throw FakeAPIError.notScripted(.startCriterion)
        }
        public var passCriterion: @Sendable (UUID, UUID, EvidenceInput, IdempotencyKey) async throws -> PlainOutcome = {
            _, _, _, _ in throw FakeAPIError.notScripted(.passCriterion)
        }
        public var submitTask: @Sendable (UUID, SubmitTaskRequest, IdempotencyKey) async throws -> PlainOutcome = {
            _, _, _ in throw FakeAPIError.notScripted(.submitTask)
        }
        public var updateTag: @Sendable (UUID, UUID, HolderTagAction, IdempotencyKey) async throws -> PlainOutcome = {
            _, _, action, _ in throw FakeAPIError.notScripted(action.operation)
        }
        public var releaseTask: @Sendable (UUID, ReleaseReason, IdempotencyKey) async throws -> PlainOutcome = {
            _, _, _ in throw FakeAPIError.notScripted(.releaseTask)
        }
        public var claimNextReview: @Sendable (IdempotencyKey) async throws -> CommandOutcome<ReviewClaim> = { _ in
            throw FakeAPIError.notScripted(.claimNextReview)
        }
        public var reviewBriefing: @Sendable (UUID) async throws -> BriefingResponse = { _ in
            throw FakeAPIError.notScripted(.getReviewBriefing)
        }
        public var acknowledgeReviewBriefing: @Sendable (UUID, String, IdempotencyKey) async throws -> PlainOutcome = {
            _, _, _ in throw FakeAPIError.notScripted(.acknowledgeReviewBriefing)
        }
        public var heartbeatReview: @Sendable (UUID, IdempotencyKey) async throws -> CommandOutcome<HeartbeatResult> = {
            _, _ in throw FakeAPIError.notScripted(.heartbeatReview)
        }
        public var releaseReview: TaskCommand = { _, _ in throw FakeAPIError.notScripted(.releaseReview) }
        public var giveVerdict: @Sendable (UUID, GiveVerdictRequest, IdempotencyKey) async throws -> PlainOutcome = {
            _, _, _ in throw FakeAPIError.notScripted(.giveVerdict)
        }
        public var claimNextJob: @Sendable (IdempotencyKey) async throws -> CommandOutcome<JobClaim> = { _ in
            throw FakeAPIError.notScripted(.claimNextJob)
        }
        public var submitJobResult: @Sendable (UUID, JobResultRequest, IdempotencyKey) async throws -> PlainOutcome = {
            _, _, _ in throw FakeAPIError.notScripted(.submitJobResult)
        }

        public var askQuestion: @Sendable (UUID, AskQuestionRequest, IdempotencyKey) async throws -> CommandOutcome<AskQuestionResult> = {
            _, _, _ in throw FakeAPIError.notScripted(.askQuestion)
        }
        public var getQuestion: @Sendable (UUID, UUID) async throws -> Question = {
            _, _ in throw FakeAPIError.notScripted(.getQuestion)
        }
        public var getAccessResponse: @Sendable (UUID, UUID) async throws -> AccessRequest = {
            _, _ in throw FakeAPIError.notScripted(.getAccessResponse)
        }
        public var declareCapabilities: @Sendable (CapabilityDeclaration, IdempotencyKey) async throws -> PlainOutcome = {
            _, key in .completed(nil, key: key.value, command: .declareCapabilities)
        }
        public var requestAccess: @Sendable (UUID, RequestAccessRequest, IdempotencyKey) async throws -> CommandOutcome<AccessRequested> = {
            _, _, _ in throw FakeAPIError.notScripted(.requestAccess)
        }
        public var reportCost: @Sendable (UUID, ReportCostRequest, IdempotencyKey) async throws -> PlainOutcome = {
            _, _, _ in throw FakeAPIError.notScripted(.reportCost)
        }
        public var startAction: @Sendable (UUID, UUID, IdempotencyKey) async throws -> PlainOutcome = {
            _, _, _ in throw FakeAPIError.notScripted(.startAction)
        }
        public var reportActionDone: @Sendable (UUID, UUID, IdempotencyKey) async throws -> PlainOutcome = {
            _, _, _ in throw FakeAPIError.notScripted(.reportActionDone)
        }
        public var taskRuns: @Sendable (UUID) async throws -> TaskRunsResponse = { _ in
            throw FakeAPIError.notScripted(.getTaskRuns)
        }
        public var taskRunTranscript: @Sendable (UUID, UUID) async throws -> TaskRunTranscript = { _, _ in
            throw FakeAPIError.notScripted(.getTaskRunTranscript)
        }
        /// Takes every batch by default, as the server does: a builder's
        /// runner records its transcript as it goes (FR-200).
        public var recordTranscript: @Sendable (UUID, RecordTranscriptRequest, IdempotencyKey) async throws
            -> CommandOutcome<RecordTranscriptResult> = { _, _, key in
                .completed(nil, key: key.value, command: .recordTranscript)
            }

        public init() {}
    }

    private let state = FakeState(Answers())

    public init() {}

    public func script(_ change: (inout Answers) -> Void) { state.script(change) }
    public var calls: [FakeCall] { state.recorded }
    public func forgetCalls() { state.forget() }

    private func record(
        _ operation: ContractOperation, _ path: [String: String] = [:], key: IdempotencyKey? = nil,
        body: (any Encodable)? = nil
    ) -> Answers {
        state.record(FakeCall(operation, path: path, key: key, body: body.flatMap { FakeCall.json($0) }))
    }

    private static func id(_ uuid: UUID) -> [String: String] { ["id": uuid.contractString] }

    public func join(connection: LandingPromptConnection) async throws -> JoinInstructions {
        let query = connection == .http ? [:] : ["connection": connection.rawValue]
        return try await state.record(FakeCall(.getJoin, query: query)).join(connection)
    }

    public func next(wait: Int?) async throws -> NextItem {
        try await record(.getNext).next(wait)
    }

    public func command(key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.getCommand, ["key": key.value]).command(key)
    }

    public func chat(before: UUID?) async throws -> ChatPage {
        let query = before.map { ["before": $0.contractString] } ?? [:]
        return try await state.record(FakeCall(.getChat, query: query)).chat(before)
    }

    public func startMention(mentionID: UUID, key: IdempotencyKey) async throws -> CommandOutcome<MentionStartResult> {
        try await record(.startMention, Self.id(mentionID), key: key).startMention(mentionID, key)
    }

    public func mention(mentionID: UUID, attemptID: UUID) async throws -> MentionMaterial {
        try await state.record(FakeCall(.getMention, path: Self.id(mentionID), query: ["attempt": attemptID.contractString]))
            .mention(mentionID, attemptID)
    }

    public func replyToMention(mentionID: UUID, _ request: MentionReplyRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<MentionReplyResult> {
        try await record(.replyToMention, Self.id(mentionID), key: key, body: request).replyToMention(mentionID, request, key)
    }

    public func reportMentionCost(mentionID: UUID, _ request: MentionCostRequest, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.reportMentionCost, Self.id(mentionID), key: key, body: request).reportMentionCost(mentionID, request, key)
    }

    public func failMention(mentionID: UUID, _ request: MentionFailRequest, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.failMention, Self.id(mentionID), key: key, body: request).failMention(mentionID, request, key)
    }

    public func createTask(_ request: CreateTaskRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<AgentTaskCreated> {
        try await record(.createTask, key: key, body: request).createTask(request, key)
    }

    public func claimNextTask(key: IdempotencyKey) async throws -> CommandOutcome<TaskClaim> {
        try await record(.claimNextTask, key: key).claimNextTask(key)
    }

    public func taskBriefing(taskID: UUID) async throws -> BriefingResponse {
        try await record(.getTaskBriefing, Self.id(taskID)).taskBriefing(taskID)
    }

    public func acknowledgeTaskBriefing(taskID: UUID, briefingHash: String, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await record(
            .acknowledgeTaskBriefing, Self.id(taskID), key: key,
            body: AcknowledgeBriefingRequest(briefingHash: briefingHash)
        ).acknowledgeTaskBriefing(taskID, briefingHash, key)
    }

    public func heartbeatTask(taskID: UUID, key: IdempotencyKey) async throws -> CommandOutcome<HeartbeatResult> {
        try await record(.heartbeatTask, Self.id(taskID), key: key).heartbeatTask(taskID, key)
    }

    public func startCriterion(taskID: UUID, criterionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(
            .startCriterion, ["id": taskID.contractString, "cid": criterionID.contractString], key: key
        ).startCriterion(taskID, criterionID, key)
    }

    public func passCriterion(taskID: UUID, criterionID: UUID, evidence: EvidenceInput, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await record(
            .passCriterion, ["id": taskID.contractString, "cid": criterionID.contractString], key: key,
            body: PassCriterionRequest(evidence: evidence)
        ).passCriterion(taskID, criterionID, evidence, key)
    }

    public func submitTask(taskID: UUID, _ request: SubmitTaskRequest, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await record(.submitTask, Self.id(taskID), key: key, body: request).submitTask(taskID, request, key)
    }

    public func updateTag(taskID: UUID, tagID: UUID, _ action: HolderTagAction, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(action.operation, ["id": taskID.contractString, "tid": tagID.contractString], key: key, body: action)
            .updateTag(taskID, tagID, action, key)
    }

    public func releaseTask(taskID: UUID, reason: ReleaseReason, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.releaseTask, Self.id(taskID), key: key, body: ReleaseTaskRequest(reason: reason))
            .releaseTask(taskID, reason, key)
    }

    public func claimNextReview(key: IdempotencyKey) async throws -> CommandOutcome<ReviewClaim> {
        try await record(.claimNextReview, key: key).claimNextReview(key)
    }

    public func reviewBriefing(reviewID: UUID) async throws -> BriefingResponse {
        try await record(.getReviewBriefing, Self.id(reviewID)).reviewBriefing(reviewID)
    }

    public func acknowledgeReviewBriefing(reviewID: UUID, briefingHash: String, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await record(
            .acknowledgeReviewBriefing, Self.id(reviewID), key: key,
            body: AcknowledgeBriefingRequest(briefingHash: briefingHash)
        ).acknowledgeReviewBriefing(reviewID, briefingHash, key)
    }

    public func heartbeatReview(reviewID: UUID, key: IdempotencyKey) async throws -> CommandOutcome<HeartbeatResult> {
        try await record(.heartbeatReview, Self.id(reviewID), key: key).heartbeatReview(reviewID, key)
    }

    public func releaseReview(reviewID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.releaseReview, Self.id(reviewID), key: key).releaseReview(reviewID, key)
    }

    public func giveVerdict(reviewID: UUID, _ request: GiveVerdictRequest, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await record(.giveVerdict, Self.id(reviewID), key: key, body: request).giveVerdict(reviewID, request, key)
    }

    public func claimNextJob(key: IdempotencyKey) async throws -> CommandOutcome<JobClaim> {
        try await record(.claimNextJob, key: key).claimNextJob(key)
    }

    public func submitJobResult(jobID: UUID, _ request: JobResultRequest, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await record(.submitJobResult, Self.id(jobID), key: key, body: request)
            .submitJobResult(jobID, request, key)
    }

    public func askQuestion(taskID: UUID, _ request: AskQuestionRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<AskQuestionResult> {
        try await record(.askQuestion, Self.id(taskID), key: key, body: request).askQuestion(taskID, request, key)
    }

    public func getQuestion(taskID: UUID, questionID: UUID) async throws -> Question {
        try await record(.getQuestion, ["id": taskID.contractString, "qid": questionID.contractString])
            .getQuestion(taskID, questionID)
    }

    public func getAccessResponse(taskID: UUID, requestID: UUID) async throws -> AccessRequest {
        try await record(.getAccessResponse, ["id": taskID.contractString, "rid": requestID.contractString])
            .getAccessResponse(taskID, requestID)
    }

    public func declareCapabilities(_ request: CapabilityDeclaration, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.declareCapabilities, key: key, body: request).declareCapabilities(request, key)
    }

    public func requestAccess(taskID: UUID, _ request: RequestAccessRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<AccessRequested> {
        try await record(.requestAccess, Self.id(taskID), key: key, body: request)
            .requestAccess(taskID, request, key)
    }

    public func reportCost(taskID: UUID, _ request: ReportCostRequest, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await record(.reportCost, Self.id(taskID), key: key, body: request).reportCost(taskID, request, key)
    }

    public func startAction(taskID: UUID, actionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.startAction, ["id": taskID.contractString, "aid": actionID.contractString], key: key)
            .startAction(taskID, actionID, key)
    }

    public func startAction(taskID: UUID, actionID: UUID, evidence: OutwardAction.StartEvidence, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await record(
            .startAction, ["id": taskID.contractString, "aid": actionID.contractString], key: key,
            body: StartActionRequest(evidence: evidence)
        ).startAction(taskID, actionID, key)
    }

    public func taskRuns(taskID: UUID) async throws -> TaskRunsResponse {
        try await record(.getTaskRuns, Self.id(taskID)).taskRuns(taskID)
    }

    public func taskRunTranscript(taskID: UUID, runID: UUID) async throws -> TaskRunTranscript {
        try await record(.getTaskRunTranscript, ["id": taskID.contractString, "rid": runID.contractString])
            .taskRunTranscript(taskID, runID)
    }

    public func recordTranscript(taskID: UUID, _ request: RecordTranscriptRequest, key: IdempotencyKey) async throws
        -> CommandOutcome<RecordTranscriptResult> {
        try await record(.recordTranscript, Self.id(taskID), key: key, body: request)
            .recordTranscript(taskID, request, key)
    }

    public func reportActionDone(taskID: UUID, actionID: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.reportActionDone, ["id": taskID.contractString, "aid": actionID.contractString], key: key)
            .reportActionDone(taskID, actionID, key)
    }
}
