import Foundation

// The helper's command bodies for Hosted apps (FR-173 to FR-180), as the
// contract's openapi.json shapes them, and the catalog entry a build_image
// or deploy_app request names.

/// `HelperRequestParams.catalog_entry`: the Imaginarium entry a deploy's
/// app is named after (HA-26), as the push grant request carries it.
public struct HostedCatalogEntry: Codable, Equatable, Sendable {
    public let id: String
    public let version: Int
    public let shortName: String

    public init(id: String, version: Int, shortName: String) {
        self.id = id
        self.version = version
        self.shortName = shortName
    }

    enum CodingKeys: String, CodingKey {
        case id, version
        case shortName = "short_name"
    }
}

/// `RecordWorkSnapshotRequest` (FR-173).
public struct RecordWorkSnapshotRequest: Codable, Equatable, Sendable {
    public let helperRequestID: UUID
    public let snapshotHash: String
    public let snapshotPath: String

    public init(helperRequestID: UUID, snapshotHash: String, snapshotPath: String) {
        self.helperRequestID = helperRequestID
        self.snapshotHash = snapshotHash
        self.snapshotPath = snapshotPath
    }

    enum CodingKeys: String, CodingKey {
        case helperRequestID = "helper_request_id"
        case snapshotHash = "snapshot_hash"
        case snapshotPath = "snapshot_path"
    }
}

/// `ReportSnapshotFailedRequest` (FR-172, FR-173). The helper never reports
/// `no_helper_running`; the server's timer does.
public struct ReportSnapshotFailedRequest: Codable, Equatable, Sendable {
    public let cause: SnapshotFailureCause

    public init(cause: SnapshotFailureCause) {
        precondition(cause != .noHelperRunning, "only the server's timer reports no_helper_running")
        self.cause = cause
    }
}

/// `RecordImageDigestRequest` (FR-174).
public struct RecordImageDigestRequest: Codable, Equatable, Sendable {
    public let helperRequestID: UUID
    public let imageDigest: String
    public let snapshotHash: String

    public init(helperRequestID: UUID, imageDigest: String, snapshotHash: String) {
        self.helperRequestID = helperRequestID
        self.imageDigest = imageDigest
        self.snapshotHash = snapshotHash
    }

    enum CodingKeys: String, CodingKey {
        case helperRequestID = "helper_request_id"
        case imageDigest = "image_digest"
        case snapshotHash = "snapshot_hash"
    }
}

/// `ReportBuildUnavailableRequest` (FR-175).
public struct ReportBuildUnavailableRequest: Codable, Equatable, Sendable {
    public let cause: BuildUnavailableCause

    public init(cause: BuildUnavailableCause) {
        precondition(cause != .noHelperRunning, "only the server's timer reports no_helper_running")
        self.cause = cause
    }
}

/// `StartDeployRequest`: the helper's Start action, with the push grant
/// the receipt must name (FR-177, FR-178).
public struct StartDeployRequest: Codable, Equatable, Sendable {
    public let helperRequestID: UUID
    public let grantID: String

    public init(helperRequestID: UUID, grantID: String) {
        self.helperRequestID = helperRequestID
        self.grantID = grantID
    }

    enum CodingKeys: String, CodingKey {
        case helperRequestID = "helper_request_id"
        case grantID = "grant_id"
    }
}

/// `StopDeployRequest`: the helper stops Deploy a live app before Start
/// action (FR-180).
public struct StopDeployRequest: Codable, Equatable, Sendable {
    public let cause: DeployStopCause

    public init(cause: DeployStopCause) { self.cause = cause }
}

/// `DeployReceipt` (FR-178). Every field is kept as the hosting service
/// wrote it, `signed_at` included, so the receipt goes to the server
/// verbatim and its signature still covers the same bytes.
public struct DeployReceipt: Codable, Equatable, Sendable {
    public let keyID: String
    public let grantID: String
    public let address: String
    public let imageDigest: String
    public let actionID: String
    public let taskID: String
    public let workspaceID: String
    public let signedAt: String
    public let signature: String

    public init(
        keyID: String, grantID: String, address: String, imageDigest: String, actionID: String, taskID: String,
        workspaceID: String, signedAt: String, signature: String
    ) {
        self.keyID = keyID
        self.grantID = grantID
        self.address = address
        self.imageDigest = imageDigest
        self.actionID = actionID
        self.taskID = taskID
        self.workspaceID = workspaceID
        self.signedAt = signedAt
        self.signature = signature
    }

    enum CodingKeys: String, CodingKey {
        case address, signature
        case keyID = "key_id"
        case grantID = "grant_id"
        case imageDigest = "image_digest"
        case actionID = "action_id"
        case taskID = "task_id"
        case workspaceID = "workspace_id"
        case signedAt = "signed_at"
    }
}

/// `RecordDeployReceiptRequest` (FR-178).
public struct RecordDeployReceiptRequest: Codable, Equatable, Sendable {
    public let receipt: DeployReceipt

    public init(receipt: DeployReceipt) { self.receipt = receipt }
}

/// `ReportDeployFailedRequest`: a failure after Start action (FR-180).
public struct ReportDeployFailedRequest: Codable, Equatable, Sendable {
    public let cause: DeployFailureCause

    public init(cause: DeployFailureCause) {
        precondition(cause != .noHelperRunning, "only the server's timer reports no_helper_running")
        self.cause = cause
    }
}
