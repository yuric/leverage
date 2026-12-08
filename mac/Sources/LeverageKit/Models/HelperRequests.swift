import Foundation

/// `HelperRequestParams`: the non-secret inputs a request carries (IN-22).
/// Which fields are set depends on the request's kind.
public struct HelperRequestParams: Codable, Equatable, Sendable {
    public let provider: Provider?
    public let credentialKind: CredentialKind?
    /// A start request's harness, so the helper never infers a token run (ADR 0024 item 6).
    public let harness: Harness?
    public let role: SeatRole?
    /// The seat's model; nil for the tool's default.
    public let model: String?
    /// The seat's effort; nil for the tool's default.
    public let effort: String?
    /// A start request's task to continue; at most one of `taskID` and
    /// `reviewID` is set (HD-1, HD-9).
    public let taskID: UUID?
    /// A start request's review to continue.
    public let reviewID: UUID?
    /// A start request's per-run spend ceiling in US dollars, as the
    /// contract's decimal string: an API token's `run_spend_ceiling`, which
    /// the helper hands the runner as `LEVERAGE_RUN_SPEND_CEILING` (FR-077,
    /// ADR 0024 item 16). Nil for a login.
    public let runSpendCeiling: String?
    /// A snapshot_work, build_image or deploy_app request's Deploy a live
    /// app (FR-173, FR-174, FR-177).
    public let actionID: UUID?
    /// A build_image request's snapshot hash, recorded at Submit (FR-174).
    public let snapshotHash: String?
    /// A deploy_app request's approved image digest (FR-176, FR-177).
    public let imageDigest: String?
    /// A deploy_app request's workspace, which the push grant names (FR-177).
    public let workspaceID: UUID?
    /// A set_share request's setting: true for Share on (FR-187).
    public let shared: Bool?
    /// A set_share request's change sequence, greater than every earlier
    /// Share of the action's, which the hosting service holds later Shares
    /// to (FR-187). Nil from a server that queues none.
    public let shareSequence: Int?
    /// A rename_app request's change sequence, from the same sequence space
    /// as Share's, which the helper sends to the hosting service's rename
    /// as `rename_sequence` (FR-205).
    public let renameSequence: Int?
    /// A rename_app request's prefix, as the owner typed it; the hosting
    /// service adds a hyphen and four random characters (HA-28, FR-205).
    public let prefix: String?
    /// A build_image or deploy_app request's Imaginarium catalog entry, or
    /// nil for a task not from the gallery (FR-174, FR-177, HA-26).
    public let catalogEntry: HostedCatalogEntry?
    /// A remove_app request with scope deploy: the push grant of the waived
    /// deploy's last Start action (FR-180).
    public let grantID: String?
    /// A remove_app request's reach (FR-180, FR-187).
    public let scope: RemoveAppScope?
    /// A snapshot_work request's work folder: the task's work reference, a
    /// local folder's path, absolute or under `~/` (FR-172, FR-173).
    public let workReference: String?

    public init(
        provider: Provider? = nil, credentialKind: CredentialKind? = nil, role: SeatRole? = nil,
        model: String? = nil, effort: String? = nil, taskID: UUID? = nil, reviewID: UUID? = nil,
        harness: Harness? = nil, runSpendCeiling: String? = nil, actionID: UUID? = nil,
        snapshotHash: String? = nil, imageDigest: String? = nil, workspaceID: UUID? = nil, shared: Bool? = nil,
        catalogEntry: HostedCatalogEntry? = nil, grantID: String? = nil, scope: RemoveAppScope? = nil,
        workReference: String? = nil, shareSequence: Int? = nil, renameSequence: Int? = nil, prefix: String? = nil
    ) {
        self.provider = provider
        self.credentialKind = credentialKind
        self.role = role
        self.model = model
        self.effort = effort
        self.taskID = taskID
        self.reviewID = reviewID
        self.harness = harness
        self.runSpendCeiling = runSpendCeiling
        self.actionID = actionID
        self.snapshotHash = snapshotHash
        self.imageDigest = imageDigest
        self.workspaceID = workspaceID
        self.shared = shared
        self.shareSequence = shareSequence
        self.renameSequence = renameSequence
        self.prefix = prefix
        self.catalogEntry = catalogEntry
        self.grantID = grantID
        self.scope = scope
        self.workReference = workReference
    }

    enum CodingKeys: String, CodingKey {
        case provider, role, model, effort, harness, shared, prefix
        case actionID = "action_id"
        case snapshotHash = "snapshot_hash"
        case imageDigest = "image_digest"
        case workspaceID = "workspace_id"
        case catalogEntry = "catalog_entry"
        case grantID = "grant_id"
        case scope
        case workReference = "work_reference"
        case shareSequence = "share_sequence"
        case renameSequence = "rename_sequence"
        case taskID = "task_id"
        case reviewID = "review_id"
        case credentialKind = "credential_kind"
        case runSpendCeiling = "run_spend_ceiling"
    }
}

/// `InstallOffer`: what would be installed for a missing tool, and from
/// where, or that Leverage cannot install it (PV-5).
public struct InstallOffer: Codable, Equatable, Sendable {
    public let installable: Bool
    public let what: String?
    public let sourceURL: URL?

    public init(installable: Bool, what: String?, sourceURL: URL?) {
        self.installable = installable
        self.what = what
        self.sourceURL = sourceURL
    }

    enum CodingKeys: String, CodingKey {
        case installable, what
        case sourceURL = "source_url"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(installable, forKey: .installable)
        try container.encode(what, forKey: .what)
        try container.encode(sourceURL?.absoluteString, forKey: .sourceURL)
    }
}

/// `HelperCheckProgress`: one check's state while a request runs; what the
/// helper reports through `report_request_progress` (IN-23). `detail` is sent
/// only on failed post-sign-in checks (`test_prompt`, `token_works`).
public struct HelperCheckProgress: Codable, Equatable, Sendable {
    public let check: HelperCheck
    public let state: HelperCheckState
    public let failure: HelperCheckFailure?
    public let install: InstallOffer?
    public let detail: String?

    public init(check: HelperCheck, state: HelperCheckState, failure: HelperCheckFailure? = nil,
                install: InstallOffer? = nil, detail: String? = nil) {
        self.check = check
        self.state = state
        self.failure = failure
        self.install = install
        self.detail = detail
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        check = try container.decode(HelperCheck.self, forKey: .check)
        state = try container.decode(HelperCheckState.self, forKey: .state)
        failure = try container.decodeIfPresent(HelperCheckFailure.self, forKey: .failure)
        install = try container.decodeIfPresent(InstallOffer.self, forKey: .install)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(check, forKey: .check)
        try container.encode(state, forKey: .state)
        try container.encode(failure, forKey: .failure)
        try container.encode(install, forKey: .install)
        try container.encodeIfPresent(detail, forKey: .detail)
    }

    enum CodingKeys: String, CodingKey {
        case check, state, failure, install, detail
    }
}

/// `HelperCheckResult`: one check's end.
public struct HelperCheckResult: Codable, Equatable, Sendable {
    public let check: HelperCheck
    public let passed: Bool
    public let failure: HelperCheckFailure?
    public let detail: String?

    public init(check: HelperCheck, passed: Bool, failure: HelperCheckFailure? = nil, detail: String? = nil) {
        self.check = check
        self.passed = passed
        self.failure = failure
        self.detail = detail
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        check = try container.decode(HelperCheck.self, forKey: .check)
        passed = try container.decode(Bool.self, forKey: .passed)
        failure = try container.decodeIfPresent(HelperCheckFailure.self, forKey: .failure)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(check, forKey: .check)
        try container.encode(passed, forKey: .passed)
        try container.encode(failure, forKey: .failure)
        try container.encodeIfPresent(detail, forKey: .detail)
    }

    enum CodingKeys: String, CodingKey {
        case check, passed, failure, detail
    }
}

/// `HelperRequestResult`: how a request ended; what the helper reports
/// through `report_request_result`. `plan` and `accountEmail` go to the
/// credential's row only (IN-25). `appFound`, for a finished remove_app
/// only: whether the hosting service had an app of the task to take down
/// (FR-180); sent only when known. `appLeft`, for a finished remove_app
/// too: the state the hosting service reported the app in once the removal
/// was done (`reserved`, `live` or `removed`), so the server can tell a
/// removal that took down an earlier deploy only from one that took the
/// app (FR-187); sent only when the service named an app. `appName` and
/// `appAddress`, for a finished rename_app or read_app_name: the app's name
/// and address as the hosting service answered them; the server records an
/// address other than the one it holds and writes app.renamed (FR-205).
/// `renameNotMade`, for a failed rename_app: true when the hosting service
/// did not rename the app (no call was sent, or the first call sent was
/// refused for good); sent only then, so a failed rename that does not say
/// so may have been made (FR-205).
public struct HelperRequestResult: Codable, Equatable, Sendable {
    public let outcome: HelperRequestOutcome
    public let checks: [HelperCheckResult]
    public let toolVersion: String?
    public let plan: String?
    public let accountEmail: String?
    public let appFound: Bool?
    public let appLeft: String?
    public let appName: String?
    public let appAddress: String?
    public let renameNotMade: Bool?

    public init(
        outcome: HelperRequestOutcome, checks: [HelperCheckResult], toolVersion: String?, plan: String? = nil,
        accountEmail: String? = nil, appFound: Bool? = nil, appLeft: String? = nil, appName: String? = nil,
        appAddress: String? = nil, renameNotMade: Bool? = nil
    ) {
        self.outcome = outcome
        self.checks = checks
        self.toolVersion = toolVersion
        self.plan = plan
        self.accountEmail = accountEmail
        self.appFound = appFound
        self.appLeft = appLeft
        self.appName = appName
        self.appAddress = appAddress
        self.renameNotMade = renameNotMade
    }

    enum CodingKeys: String, CodingKey {
        case outcome, checks, plan
        case toolVersion = "tool_version"
        case accountEmail = "account_email"
        case appFound = "app_found"
        case appLeft = "app_left"
        case appName = "app_name"
        case appAddress = "app_address"
        case renameNotMade = "rename_not_made"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(outcome, forKey: .outcome)
        try container.encode(checks, forKey: .checks)
        try container.encode(toolVersion, forKey: .toolVersion)
        try container.encode(plan, forKey: .plan)
        try container.encode(accountEmail, forKey: .accountEmail)
        try container.encodeIfPresent(appFound, forKey: .appFound)
        try container.encodeIfPresent(appLeft, forKey: .appLeft)
        try container.encodeIfPresent(appName, forKey: .appName)
        try container.encodeIfPresent(appAddress, forKey: .appAddress)
        try container.encodeIfPresent(renameNotMade, forKey: .renameNotMade)
    }
}

/// `HelperRequest`: one request to the helper.
public struct HelperRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let kind: HelperRequestKind
    public let seatID: UUID?
    public let credentialID: UUID?
    public let state: HelperRequestState
    public let requestedAt: Date
    public let pickedUpAt: Date?
    public let finishedAt: Date?
    public let result: HelperRequestResult?
    public let params: HelperRequestParams
    /// Each check's state, for a run_add_checks, verify or open_sign_in
    /// request (`HelperCheckProgress` entries of `RequestProgress`).
    public let progress: [HelperCheckProgress]
    /// The step a hosted apps request last reported
    /// (`HostedRequestProgress` entries of `RequestProgress`), or nil.
    public let step: HostedRequestProgress.Step?
    /// Changes with every report; give it back as `changedAfter`.
    public let updatedAt: Date

    public init(
        id: UUID, kind: HelperRequestKind, seatID: UUID? = nil, credentialID: UUID? = nil,
        state: HelperRequestState, requestedAt: Date, pickedUpAt: Date? = nil, finishedAt: Date? = nil,
        result: HelperRequestResult? = nil, params: HelperRequestParams = HelperRequestParams(),
        progress: [HelperCheckProgress] = [], step: HostedRequestProgress.Step? = nil, updatedAt: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.seatID = seatID
        self.credentialID = credentialID
        self.state = state
        self.requestedAt = requestedAt
        self.pickedUpAt = pickedUpAt
        self.finishedAt = finishedAt
        self.result = result
        self.params = params
        self.progress = progress
        self.step = step
        self.updatedAt = updatedAt ?? requestedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, state, result, params, progress
        case seatID = "seat_id"
        case credentialID = "credential_id"
        case requestedAt = "requested_at"
        case pickedUpAt = "picked_up_at"
        case finishedAt = "finished_at"
        case updatedAt = "updated_at"
    }

    /// One `RequestProgress` entry: a check's state or a hosted step.
    private enum Entry: Codable {
        case check(HelperCheckProgress)
        case step(HostedRequestProgress)

        private enum Keys: String, CodingKey { case step }

        init(from decoder: any Decoder) throws {
            if try decoder.container(keyedBy: Keys.self).contains(.step) {
                self = .step(try HostedRequestProgress(from: decoder))
            } else {
                self = .check(try HelperCheckProgress(from: decoder))
            }
        }

        func encode(to encoder: any Encoder) throws {
            switch self {
            case .check(let check): try check.encode(to: encoder)
            case .step(let step): try step.encode(to: encoder)
            }
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(HelperRequestKind.self, forKey: .kind)
        seatID = try container.decodeIfPresent(UUID.self, forKey: .seatID)
        credentialID = try container.decodeIfPresent(UUID.self, forKey: .credentialID)
        state = try container.decode(HelperRequestState.self, forKey: .state)
        requestedAt = try container.decode(Date.self, forKey: .requestedAt)
        pickedUpAt = try container.decodeIfPresent(Date.self, forKey: .pickedUpAt)
        finishedAt = try container.decodeIfPresent(Date.self, forKey: .finishedAt)
        result = try container.decodeIfPresent(HelperRequestResult.self, forKey: .result)
        params = try container.decode(HelperRequestParams.self, forKey: .params)
        let entries = try container.decode([Entry].self, forKey: .progress)
        progress = entries.compactMap { if case .check(let check) = $0 { check } else { nil } }
        step = entries.compactMap { if case .step(let step) = $0 { step.step } else { nil } }.last
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(seatID, forKey: .seatID)
        try container.encodeIfPresent(credentialID, forKey: .credentialID)
        try container.encode(state, forKey: .state)
        try container.encode(requestedAt, forKey: .requestedAt)
        try container.encodeIfPresent(pickedUpAt, forKey: .pickedUpAt)
        try container.encodeIfPresent(finishedAt, forKey: .finishedAt)
        try container.encodeIfPresent(result, forKey: .result)
        try container.encode(params, forKey: .params)
        let entries = progress.map(Entry.check) + (step.map { [Entry.step(HostedRequestProgress(step: $0))] } ?? [])
        try container.encode(entries, forKey: .progress)
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

/// `HelperRequestStatus`: `GET /v1/owner/helper-requests/{id}`.
public struct HelperRequestStatus: Codable, Equatable, Sendable {
    public let request: HelperRequest
    public let asOfSeq: Int

    public init(request: HelperRequest, asOfSeq: Int) {
        self.request = request
        self.asOfSeq = asOfSeq
    }

    enum CodingKeys: String, CodingKey {
        case request
        case asOfSeq = "as_of_seq"
    }
}

/// `HelperCredentialList`: `GET /v1/helper/credentials`, the workspace the
/// helper's token belongs to and the id of every credential it holds.
public struct HelperCredentialList: Codable, Equatable, Sendable {
    public let workspaceID: UUID
    public let credentialIDs: [UUID]

    public let discardedLoginIDs: [UUID]?

    public init(workspaceID: UUID, credentialIDs: [UUID], discardedLoginIDs: [UUID]? = nil) {
        self.discardedLoginIDs = discardedLoginIDs
        self.workspaceID = workspaceID
        self.credentialIDs = credentialIDs
    }

    enum CodingKeys: String, CodingKey {
        case discardedLoginIDs = "discarded_login_ids"
        case workspaceID = "workspace_id"
        case credentialIDs = "credential_ids"
    }
}

/// `HelperNext`: `GET /v1/helper/next`; nil when there is nothing to do.
public struct HelperNext: Codable, Equatable, Sendable {
    public let request: HelperRequest?

    public init(request: HelperRequest?) {
        self.request = request
    }
}
