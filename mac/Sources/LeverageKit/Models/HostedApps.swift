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
    public let helperRequestID: UUID
    public let cause: SnapshotFailureCause

    public init(helperRequestID: UUID, cause: SnapshotFailureCause) {
        precondition(cause != .noHelperRunning, "only the server's timer reports no_helper_running")
        self.helperRequestID = helperRequestID
        self.cause = cause
    }

    enum CodingKeys: String, CodingKey {
        case cause
        case helperRequestID = "helper_request_id"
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
    public let helperRequestID: UUID
    public let cause: BuildUnavailableCause

    public init(helperRequestID: UUID, cause: BuildUnavailableCause) {
        precondition(cause != .noHelperRunning, "only the server's timer reports no_helper_running")
        self.helperRequestID = helperRequestID
        self.cause = cause
    }

    enum CodingKeys: String, CodingKey {
        case cause
        case helperRequestID = "helper_request_id"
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
    public let helperRequestID: UUID
    public let cause: DeployStopCause

    public init(helperRequestID: UUID, cause: DeployStopCause) {
        self.helperRequestID = helperRequestID
        self.cause = cause
    }

    enum CodingKeys: String, CodingKey {
        case cause
        case helperRequestID = "helper_request_id"
    }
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

/// `HostedRequestProgress`: the step a snapshot_work, build_image,
/// deploy_app, set_share, rename_app or remove_app request is on, sent at least every
/// 30 seconds while the helper works on it (FR-173, FR-175, FR-180,
/// FR-187).
public struct HostedRequestProgress: Codable, Equatable, Sendable {
    public enum Step: String, Codable, Sendable {
        case snapshot, build, upload
        case startDatabase = "start_database"
        case healthCheck = "health_check"
        /// set_share's one step.
        case share
        /// rename_app's one step (FR-205).
        case rename
        /// remove_app's one step.
        case remove
    }

    public let step: Step

    public init(step: Step) { self.step = step }
}

/// `HelperRequestParams.scope` of a remove_app request (FR-180, FR-187).
public enum RemoveAppScope: String, Codable, Sendable {
    /// Only what the deploy of the request's grant made: a waived deploy.
    case deploy
    /// The whole app, its database and its images: Remove app.
    case app
}

/// `RecordDeployReceiptRequest` (FR-178). The receipt goes to the server as
/// the hosting service wrote it, byte for byte: `receiptJSON` is that JSON
/// object's text, and the body is `{"receipt":` it `}`.
public struct RecordDeployReceiptRequest: Codable, Equatable, Sendable, PreencodedJSONBody {
    public let receipt: DeployReceipt
    /// The receipt object's text as the hosting service wrote it.
    public let receiptJSON: Data

    /// From the hosting service's text of the receipt object; it must read
    /// as a `DeployReceipt`.
    public init(receiptJSON: Data) throws {
        receipt = try JSONDecoder().decode(DeployReceipt.self, from: receiptJSON)
        self.receiptJSON = receiptJSON
    }

    /// From a receipt with no text of its own: its encoding is its text.
    public init(receipt: DeployReceipt) {
        self.receipt = receipt
        receiptJSON = (try? JSONEncoder().encode(receipt)) ?? Data()
    }

    public var jsonBody: Data { Data(#"{"receipt":"#.utf8) + receiptJSON + Data("}".utf8) }

    enum CodingKeys: String, CodingKey { case receipt }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(receipt: try container.decode(DeployReceipt.self, forKey: .receipt))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(receipt, forKey: .receipt)
    }
}

/// `ReportDeployFailedRequest`: a failure after Start action (FR-180).
public struct ReportDeployFailedRequest: Codable, Equatable, Sendable {
    public let helperRequestID: UUID
    public let cause: DeployFailureCause

    public init(helperRequestID: UUID, cause: DeployFailureCause) {
        precondition(cause != .noHelperRunning, "only the server's timer reports no_helper_running")
        self.helperRequestID = helperRequestID
        self.cause = cause
    }

    enum CodingKeys: String, CodingKey {
        case cause
        case helperRequestID = "helper_request_id"
    }
}

/// `LiveApp`: what the Live app card shows for the task's Deploy a live
/// app, read from the task page (FR-181). A step this version does not know
/// reads as `.unknown`, and a helper step it does not know as nil, so a
/// newer server never breaks the page.
public struct LiveApp: Codable, Equatable, Sendable {
    public enum Step: Equatable, Sendable, Codable {
        case notStarted, snapshot, build, waitingForApproval, uploading, deploying, live, failed
        case removed, waived, cancelled
        case unknown(String)

        static let known: [(String, Step)] = [
            ("not_started", .notStarted), ("snapshot", .snapshot), ("build", .build),
            ("waiting_for_approval", .waitingForApproval), ("uploading", .uploading), ("deploying", .deploying),
            ("live", .live), ("failed", .failed), ("removed", .removed), ("waived", .waived),
            ("cancelled", .cancelled),
        ]

        public init(rawValue: String) { self = Self.known.first { $0.0 == rawValue }?.1 ?? .unknown(rawValue) }

        public var rawValue: String {
            if case .unknown(let value) = self { return value }
            return Self.known.first { $0.1 == self }?.0 ?? ""
        }

        public init(from decoder: any Decoder) throws {
            self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    public let actionID: UUID
    public let workspaceID: UUID
    public let step: Step
    /// The step the helper last reported (`HostedRequestProgress`), or nil.
    public let helperStep: HostedRequestProgress.Step?
    /// Why it failed or stopped, as the contract names the cause, or nil.
    public let cause: String?
    /// The app's address from its receipt, or nil before one.
    public let address: String?
    public let shared: Bool
    /// Whether the last Share change ended with no recorded success: it
    /// failed, timed out or has not been reported, so `shared` may not be
    /// what the hosting service holds (FR-187). An older server reads as false.
    public let shareUnconfirmed: Bool
    /// The change the owner asked for that the helper has not yet reported,
    /// or nil (FR-187). An older server, which sends none, and a change this
    /// version does not know both read as nil.
    public let pending: Pending?
    /// A timed-out change still awaits the helper's word that it stopped.
    public let awaitingChangeAcknowledgment: Bool
    /// Whether the card offers Share on or Share off: the server says so from
    /// the checks Set app share makes, and the Mac adds no rule (FR-181). An
    /// older server, which sends none, reads as false.
    public let shareOffered: Bool
    /// Whether the card offers Make private, a Share off whatever `shared`
    /// says: the server offers it while the sharing is not confirmed and on
    /// a cancelled task (FR-187). An older server reads as false.
    public let makePrivateOffered: Bool
    /// Whether the card offers Remove app, from the checks Remove app makes
    /// (FR-181). An older server, which sends none, reads as false.
    public let removeOffered: Bool
    /// The failed teardown the server selected for Remove app.
    public let removeRetryItemID: UUID?
    /// Whether the card offers Rename: the server's renaming setting is on
    /// and Rename app would be accepted now, from the checks Rename app
    /// makes (FR-205). An older server, which sends none, reads as false, so
    /// the card never offers Rename unless the server says so.
    public let renameOffered: Bool
    /// The seq of the last event about the deploy, its own and its holds'.
    /// Each card command sends it back as `live_app_revision`, so the server
    /// refuses a click on a card that has since changed (FR-176, FR-187).
    /// An older server, which sends none, reads as nil.
    public let revision: Int?

    /// `LiveApp.pending`: a Share on, Share off, Rename or Remove app still
    /// being made.
    public enum Pending: String, Codable, Equatable, Sendable, CaseIterable {
        case shareOn = "share_on"
        case shareOff = "share_off"
        case rename
        case remove
    }

    public init(
        actionID: UUID, workspaceID: UUID, step: Step, helperStep: HostedRequestProgress.Step? = nil,
        cause: String? = nil, address: String? = nil, shared: Bool = false, shareUnconfirmed: Bool = false,
        pending: Pending? = nil, awaitingChangeAcknowledgment: Bool = false, shareOffered: Bool = false, makePrivateOffered: Bool = false,
        removeOffered: Bool = false, removeRetryItemID: UUID? = nil, revision: Int? = nil,
        renameOffered: Bool = false
    ) {
        self.renameOffered = renameOffered
        self.shareUnconfirmed = shareUnconfirmed
        self.makePrivateOffered = makePrivateOffered
        self.revision = revision
        self.actionID = actionID
        self.workspaceID = workspaceID
        self.step = step
        self.helperStep = helperStep
        self.cause = cause
        self.address = address
        self.shared = shared
        self.pending = pending
        self.awaitingChangeAcknowledgment = awaitingChangeAcknowledgment
        self.shareOffered = shareOffered
        self.removeOffered = removeOffered
        self.removeRetryItemID = removeRetryItemID
    }

    enum CodingKeys: String, CodingKey {
        case step, cause, address, shared, pending, revision
        case awaitingChangeAcknowledgment = "awaiting_change_acknowledgment"
        case shareOffered = "share_offered"
        case shareUnconfirmed = "share_unconfirmed"
        case makePrivateOffered = "make_private_offered"
        case removeOffered = "remove_offered"
        case removeRetryItemID = "remove_retry_item_id"
        case renameOffered = "rename_offered"
        case actionID = "action_id"
        case workspaceID = "workspace_id"
        case helperStep = "helper_step"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        actionID = try container.decode(UUID.self, forKey: .actionID)
        workspaceID = try container.decode(UUID.self, forKey: .workspaceID)
        step = try container.decode(Step.self, forKey: .step)
        helperStep = (try container.decodeIfPresent(String.self, forKey: .helperStep))
            .flatMap(HostedRequestProgress.Step.init(rawValue:))
        cause = try container.decodeIfPresent(String.self, forKey: .cause)
        address = try container.decodeIfPresent(String.self, forKey: .address)
        shared = try container.decodeIfPresent(Bool.self, forKey: .shared) ?? false
        pending = (try container.decodeIfPresent(String.self, forKey: .pending)).flatMap(Pending.init(rawValue:))
        awaitingChangeAcknowledgment = try container.decodeIfPresent(Bool.self, forKey: .awaitingChangeAcknowledgment) ?? false
        shareOffered = try container.decodeIfPresent(Bool.self, forKey: .shareOffered) ?? false
        removeRetryItemID = try container.decodeIfPresent(UUID.self, forKey: .removeRetryItemID)
        removeOffered = try container.decodeIfPresent(Bool.self, forKey: .removeOffered) ?? false
        shareUnconfirmed = try container.decodeIfPresent(Bool.self, forKey: .shareUnconfirmed) ?? false
        makePrivateOffered = try container.decodeIfPresent(Bool.self, forKey: .makePrivateOffered) ?? false
        renameOffered = try container.decodeIfPresent(Bool.self, forKey: .renameOffered) ?? false
        revision = try container.decodeIfPresent(Int.self, forKey: .revision)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(actionID, forKey: .actionID)
        try container.encode(workspaceID, forKey: .workspaceID)
        try container.encodeIfPresent(revision, forKey: .revision)
        try container.encode(step, forKey: .step)
        try container.encode(helperStep, forKey: .helperStep)
        try container.encode(cause, forKey: .cause)
        try container.encode(address, forKey: .address)
        try container.encode(shared, forKey: .shared)
        try container.encode(pending, forKey: .pending)
        try container.encode(awaitingChangeAcknowledgment, forKey: .awaitingChangeAcknowledgment)
        try container.encode(shareOffered, forKey: .shareOffered)
        try container.encode(removeOffered, forKey: .removeOffered)
        try container.encode(removeRetryItemID, forKey: .removeRetryItemID)
        try container.encode(shareUnconfirmed, forKey: .shareUnconfirmed)
        try container.encode(makePrivateOffered, forKey: .makePrivateOffered)
        try container.encode(renameOffered, forKey: .renameOffered)
    }
}
