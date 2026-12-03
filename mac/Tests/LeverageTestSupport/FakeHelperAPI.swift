import Foundation
import LeverageKit

/// An in-memory `HelperAPI` for the helper's tests. The test scripts the
/// answers it needs (`script { $0.next = { _ in HelperNext(request: nil) } }`);
/// every other call throws `FakeAPIError.notScripted`. Every call is
/// recorded, in order, in `calls`.
public final class FakeHelperAPI: HelperAPI, @unchecked Sendable {
    public struct Answers: Sendable {
        public var next: @Sendable (Int?) async throws -> HelperNext = { _ in
            throw FakeAPIError.notScripted(.getHelperNext)
        }
        public var listCredentials: @Sendable () async throws -> HelperCredentialList = {
            throw FakeAPIError.notScripted(.listHelperCredentials)
        }
        public var reportRequestProgress: @Sendable (UUID, HelperCheckProgress, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.reportRequestProgress) }
        public var reportRequestResult: @Sendable (UUID, HelperRequestResult, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.reportRequestResult) }
        public var issueSeatToken: @Sendable (UUID, IdempotencyKey) async throws
            -> CommandOutcome<SeatTokenPickupAnswer> = { _, _ in throw FakeAPIError.notScripted(.issueSeatToken) }
        public var reportRunStarted: @Sendable (UUID, RunStartedReport, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.reportRunStarted) }
        public var reportRunStopped: @Sendable (UUID, RunStoppedReport, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.reportRunStopped) }
        public var reportReading: @Sendable (UUID, CredentialReading, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.reportReading) }
        public var reportLimit: @Sendable (UUID, LimitReport, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.reportLimit) }
        public var reportSignedOut: @Sendable (UUID, SignOutReport, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.reportSignedOut) }
        public var recordWorkSnapshot: @Sendable (UUID, RecordWorkSnapshotRequest, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.recordWorkSnapshot) }
        public var reportSnapshotFailed: @Sendable (UUID, ReportSnapshotFailedRequest, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.reportSnapshotFailed) }
        public var recordImageDigest: @Sendable (UUID, RecordImageDigestRequest, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.recordImageDigest) }
        public var reportBuildUnavailable: @Sendable (UUID, ReportBuildUnavailableRequest, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.reportBuildUnavailable) }
        public var startDeploy: @Sendable (UUID, StartDeployRequest, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.startDeploy) }
        public var stopDeploy: @Sendable (UUID, StopDeployRequest, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.stopDeploy) }
        public var recordDeployReceipt: @Sendable (UUID, RecordDeployReceiptRequest, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.recordDeployReceipt) }
        public var reportDeployFailed: @Sendable (UUID, ReportDeployFailedRequest, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.reportDeployFailed) }
        public var reportHostedProgress: @Sendable (UUID, HostedRequestProgress, IdempotencyKey) async throws
            -> PlainOutcome = { _, _, _ in throw FakeAPIError.notScripted(.reportRequestProgress) }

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

    public func next(wait: Int?) async throws -> HelperNext {
        try await record(.getHelperNext).next(wait)
    }

    public func listCredentials() async throws -> HelperCredentialList {
        try await record(.listHelperCredentials).listCredentials()
    }

    public func reportRequestProgress(requestID: UUID, _ progress: HelperCheckProgress, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await record(.reportRequestProgress, Self.id(requestID), key: key, body: progress)
            .reportRequestProgress(requestID, progress, key)
    }

    public func reportRequestResult(requestID: UUID, _ result: HelperRequestResult, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await record(
            .reportRequestResult, Self.id(requestID), key: key, body: ReportRequestResultRequest(result: result)
        ).reportRequestResult(requestID, result, key)
    }

    public func issueSeatToken(requestID: UUID, key: IdempotencyKey) async throws
        -> CommandOutcome<SeatTokenPickupAnswer> {
        try await record(.issueSeatToken, Self.id(requestID), key: key).issueSeatToken(requestID, key)
    }

    public func reportRunStarted(seatID: UUID, _ report: RunStartedReport, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await record(.reportRunStarted, Self.id(seatID), key: key, body: report)
            .reportRunStarted(seatID, report, key)
    }

    public func reportRunStopped(seatID: UUID, _ report: RunStoppedReport, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await record(.reportRunStopped, Self.id(seatID), key: key, body: report)
            .reportRunStopped(seatID, report, key)
    }

    public func reportReading(credentialID: UUID, _ reading: CredentialReading, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await record(.reportReading, Self.id(credentialID), key: key, body: reading)
            .reportReading(credentialID, reading, key)
    }

    public func reportLimit(credentialID: UUID, _ report: LimitReport, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await record(.reportLimit, Self.id(credentialID), key: key, body: report)
            .reportLimit(credentialID, report, key)
    }

    public func reportSignedOut(credentialID: UUID, _ report: SignOutReport, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await record(.reportSignedOut, Self.id(credentialID), key: key, body: report)
            .reportSignedOut(credentialID, report, key)
    }

    public func recordWorkSnapshot(taskID: UUID, _ body: RecordWorkSnapshotRequest, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.recordWorkSnapshot, Self.id(taskID), key: key, body: body).recordWorkSnapshot(taskID, body, key)
    }

    public func reportSnapshotFailed(taskID: UUID, _ body: ReportSnapshotFailedRequest, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.reportSnapshotFailed, Self.id(taskID), key: key, body: body).reportSnapshotFailed(taskID, body, key)
    }

    public func recordImageDigest(actionID: UUID, _ body: RecordImageDigestRequest, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.recordImageDigest, Self.id(actionID), key: key, body: body).recordImageDigest(actionID, body, key)
    }

    public func reportBuildUnavailable(actionID: UUID, _ body: ReportBuildUnavailableRequest, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.reportBuildUnavailable, Self.id(actionID), key: key, body: body).reportBuildUnavailable(actionID, body, key)
    }

    public func startDeploy(actionID: UUID, _ body: StartDeployRequest, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.startDeploy, Self.id(actionID), key: key, body: body).startDeploy(actionID, body, key)
    }

    public func stopDeploy(actionID: UUID, _ body: StopDeployRequest, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.stopDeploy, Self.id(actionID), key: key, body: body).stopDeploy(actionID, body, key)
    }

    public func recordDeployReceipt(actionID: UUID, _ body: RecordDeployReceiptRequest, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.recordDeployReceipt, Self.id(actionID), key: key, body: body).recordDeployReceipt(actionID, body, key)
    }

    public func reportDeployFailed(actionID: UUID, _ body: ReportDeployFailedRequest, key: IdempotencyKey) async throws -> PlainOutcome {
        try await record(.reportDeployFailed, Self.id(actionID), key: key, body: body).reportDeployFailed(actionID, body, key)
    }

    public func reportHostedProgress(requestID: UUID, _ progress: HostedRequestProgress, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await record(.reportRequestProgress, Self.id(requestID), key: key, body: progress)
            .reportHostedProgress(requestID, progress, key)
    }
}
