import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `HelperAPI` over HTTP, with the helper's token.
public struct HelperClient: HelperAPI {
    public let transport: HTTPTransport

    public init(transport: HTTPTransport) {
        // Helper requests carry no lease deadline. Use the bounded report
        // retry window for commands that arrive during a workspace lock.
        self.transport = transport.retryingWorkspaceLocks(RetryPolicy(attempts: 30, pause: .seconds(2)))
    }

    public init(baseURL: URL, helperToken: String, session: URLSession = HTTPTransport.uncachedSession) {
        self.init(transport: HTTPTransport(baseURL: baseURL, token: helperToken, session: session))
    }

    public func next(wait: Int?) async throws -> HelperNext {
        // The helper's next call (IF-15) shares the IF-14 wait default.
        try await transport.read(.getHelperNext, waitSeconds: wait ?? 30)
    }

    public func listCredentials() async throws -> HelperCredentialList {
        try await transport.read(.listHelperCredentials)
    }

    public func reportRequestProgress(requestID: UUID, _ progress: HelperCheckProgress, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await transport.command(
            .reportRequestProgress, path: ["id": requestID.contractString], body: progress, key: key)
    }

    public func reportRequestResult(requestID: UUID, _ result: HelperRequestResult, key: IdempotencyKey)
        async throws -> PlainOutcome {
        // The request loop retries under this key. It must see a lost reply
        // even when the next send receives a definitive HTTP refusal.
        try await transport.retryingTransientRequests(.none).command(
            .reportRequestResult, path: ["id": requestID.contractString],
            body: ReportRequestResultRequest(result: result), key: key)
    }

    public func issueSeatToken(requestID: UUID, key: IdempotencyKey) async throws
        -> CommandOutcome<SeatTokenPickupAnswer> {
        try await transport.command(.issueSeatToken, path: ["id": requestID.contractString], key: key)
    }

    public func reportRunStarted(seatID: UUID, _ report: RunStartedReport, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await transport.command(.reportRunStarted, path: ["id": seatID.contractString], body: report, key: key)
    }

    public func reportRunStopped(seatID: UUID, _ report: RunStoppedReport, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await transport.command(.reportRunStopped, path: ["id": seatID.contractString], body: report, key: key)
    }

    public func reportLimit(credentialID: UUID, _ report: LimitReport, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await transport.command(.reportLimit, path: ["id": credentialID.contractString], body: report, key: key)
    }

    public func reportSignedOut(credentialID: UUID, _ report: SignOutReport, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await transport.command(
            .reportSignedOut, path: ["id": credentialID.contractString], body: report, key: key)
    }

    public func reportReading(credentialID: UUID, _ reading: CredentialReading, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await transport.command(
            .reportReading, path: ["id": credentialID.contractString], body: reading, key: key)
    }

    public func reportHostedProgress(requestID: UUID, _ progress: HostedRequestProgress, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await transport.command(
            .reportRequestProgress, path: ["id": requestID.contractString], body: progress, key: key)
    }

    public func recordWorkSnapshot(taskID: UUID, _ body: RecordWorkSnapshotRequest, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await transport.command(.recordWorkSnapshot, path: ["id": taskID.contractString], body: body, key: key)
    }

    public func reportSnapshotFailed(taskID: UUID, _ body: ReportSnapshotFailedRequest, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await transport.command(.reportSnapshotFailed, path: ["id": taskID.contractString], body: body, key: key)
    }

    public func recordImageDigest(actionID: UUID, _ body: RecordImageDigestRequest, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await transport.command(.recordImageDigest, path: ["id": actionID.contractString], body: body, key: key)
    }

    public func reportBuildUnavailable(actionID: UUID, _ body: ReportBuildUnavailableRequest, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await transport.command(
            .reportBuildUnavailable, path: ["id": actionID.contractString], body: body, key: key)
    }

    public func startDeploy(actionID: UUID, _ body: StartDeployRequest, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await transport.command(.startDeploy, path: ["id": actionID.contractString], body: body, key: key)
    }

    public func stopDeploy(actionID: UUID, _ body: StopDeployRequest, key: IdempotencyKey) async throws
        -> PlainOutcome {
        try await transport.command(.stopDeploy, path: ["id": actionID.contractString], body: body, key: key)
    }

    public func recordDeployReceipt(actionID: UUID, _ body: RecordDeployReceiptRequest, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await transport.command(
            .recordDeployReceipt, path: ["id": actionID.contractString], body: body, key: key)
    }

    public func reportDeployFailed(actionID: UUID, _ body: ReportDeployFailedRequest, key: IdempotencyKey)
        async throws -> PlainOutcome {
        try await transport.command(.reportDeployFailed, path: ["id": actionID.contractString], body: body, key: key)
    }
}
