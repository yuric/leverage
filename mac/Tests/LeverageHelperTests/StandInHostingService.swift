import Foundation
import LeverageKit
import LeverageTestSupport

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

/// A stand-in for the hosting service's control API (docs/hosted-apps/
/// hosting-api.md, "Mac calls"), answering in process through
/// `StubURLProtocol` on a host of its own. It also stands in for the account
/// service's `POST /hosting_tokens` on a second host: only a session equal to
/// `StandInHostingService.session` gets a token, and the hosting host takes
/// no other bearer than a token minted that way (FR-188). It checks the bearer, keeps one
/// app per task, issues grants that supersede earlier ones, starts a deploy
/// only for a digest the stand-in `docker` pushed to the grant's repository,
/// walks a deploy through its steps one per read, and signs its receipt
/// with a made-up P-256 key over the receipt's canonical bytes. It refuses
/// `binding_mismatch` and `stack_changed` as the hosting service does, and
/// `grant_expired` once a test expires the grants. Every request is
/// recorded.
final class StandInHostingService: @unchecked Sendable {
    static let session = "lvh_madeUpHostedSessionForTestsOnly000"
    static let registryPassword = "madeUpRegistryPasswordForTestsOnly"
    static let registry = "123456789012.dkr.ecr.us-east-1.amazonaws.com"

    struct Seen: Sendable {
        let method: String
        let path: String
        let authorization: String?
        let body: [String: JSONValue]?
    }

    private let lock = NSLock()
    let host = "hosting-\(UUID().uuidString.lowercased()).example"
    /// The stand-in account service's host.
    let accountsHost = "accounts-\(UUID().uuidString.lowercased()).example"
    /// The stand-in docker's state folder, where its pushes are recorded.
    let dockerState: URL

    // Scripted by a test, under `lock`.
    private var grantRefusal: (Int, String)?
    /// The digest every grant names from now on, whatever was asked.
    private var grantDigest: String?
    private var deployRefusal: (Int, String)?
    private var deployFailure: (HostedDeploy.Step, String)?
    private var unavailableAnswers = 0
    private var sharesDropped = false
    private var shareRefusal: (Int, String)?
    private var appReadRefusal: (Int, String)?
    private var grantsExpired = false
    private var renameRefusal: (Int, String)?
    /// While set, a push grant whose catalog short name is not "app" is
    /// refused `400 invalid_request`, as a service that takes no other.
    private var onlyAppShortName = false
    /// The last `rename_sequence` applied to each task's app, and the name
    /// it gave.
    private var renameApplied: [String: (sequence: Int, prefix: String)] = [:]
    /// While set, each push grant a `GatedHostingClient` asks waits until a
    /// test releases it (`holdGrants`).
    private var grantsHeld = false
    private var grantWaiters: [CheckedContinuation<Void, Never>] = []
    private var removalReadsUntilDone = 2

    // The service's own state.
    private var apps: [String: HostedApp] = [:]  // by task
    /// The action and stack each task's app was made for (hosting-api.md:
    /// `binding_mismatch`, `stack_changed`).
    private var bindings: [String: (action: String, stack: String)] = [:]  // by task
    /// The receipts' text as the stand-in wrote it, by deploy.
    private var receiptTexts: [String: String] = [:]
    private var grants: [String: (task: String, digest: String, repository: String, action: String, workspace: String)] = [:]
    private var newestGrant: [String: String] = [:]  // by task
    private var deploys: [String: (grant: String, steps: [HostedDeploy.Step], done: Int)] = [:]
    private var deployByGrant: [String: String] = [:]
    /// The grant whose deploy put each task's live version up.
    private var liveGrant: [String: String] = [:]  // by task
    private var removalReads: [String: Int] = [:]
    private var seen: [Seen] = []
    private var mintedTokens: Set<String> = []
    private var mintCalls: [Seen] = []

    init(dockerState: URL) { self.dockerState = dockerState }

    func refuseGrants(status: Int, code: String) { lock.withLock { grantRefusal = (status, code) } }
    /// Each grant from now on binds `digest`, not the digest asked, as a
    /// faulty or hostile service could answer.
    func grantFor(digest: String) { lock.withLock { grantDigest = digest } }
    /// Each `POST /v1/deploys` from now on is refused with this code.
    func refuseDeploys(status: Int, code: String) { lock.withLock { deployRefusal = (status, code) } }
    func failDeploys(at step: HostedDeploy.Step, code: String) { lock.withLock { deployFailure = (step, code) } }
    func clearFailure() { lock.withLock { deployFailure = nil } }
    func answerUnavailable(times: Int) { lock.withLock { unavailableAnswers = times } }
    func refuseShare(status: Int, code: String) { lock.withLock { shareRefusal = (status, code) } }
    /// A Share is answered as made and the app stays as it was, as a
    /// service that lost the write, or another writer after it, would leave it.
    func dropShares(_ dropped: Bool = true) { lock.withLock { sharesDropped = dropped } }
    /// The Share calls asked for so far, as the values asked.
    var shareCalls: [Bool] {
        requests.filter { $0.method == "PUT" && $0.path.hasSuffix("/share") }.compactMap {
            if case .bool(let shared)? = $0.body?["shared"] { return shared }
            return nil
        }
    }
    /// The `share_sequence` each Share call sent so far, nil where it sent none.
    var shareSequences: [JSONValue?] {
        requests.filter { $0.method == "PUT" && $0.path.hasSuffix("/share") }.map { $0.body?["share_sequence"] }
    }
    /// Every rename from now on is refused with this code.
    func refuseRenames(status: Int, code: String) { lock.withLock { renameRefusal = (status, code) } }
    /// A push grant naming a catalog short name other than "app" is refused
    /// `400 invalid_request`.
    func takeOnlyAppShortName(_ only: Bool = true) { lock.withLock { onlyAppShortName = only } }
    /// The rename calls asked for so far, as the body each sent.
    var renameCalls: [[String: JSONValue]] {
        requests.filter { $0.method == "PUT" && $0.path.hasSuffix("/app/name") }.compactMap(\.body)
    }
    /// The push grant calls asked for so far, as the body each sent.
    var grantCalls: [[String: JSONValue]] {
        requests.filter { $0.path == "/v1/push-grants" }.compactMap(\.body)
    }
    /// How many removals were asked for so far.
    var removalCalls: Int { requests.filter { $0.method == "DELETE" }.count }
    /// Every read of a task's app is answered with this refusal, as a
    /// router or gateway in front of the service could answer.
    func refuseAppReads(status: Int, code: String) { lock.withLock { appReadRefusal = (status, code) } }
    /// Every grant's `expires_at` has passed: a deploy is refused `409
    /// grant_expired`.
    func expireGrants() { lock.withLock { grantsExpired = true } }
    /// Each push grant from now on waits until `releaseGrants`, as a slow
    /// network or a busy hosting service would; nothing is reserved before,
    /// and the service's other calls are answered meanwhile.
    func holdGrants() { lock.withLock { grantsHeld = true } }
    /// Sends every held push grant on, and those asked from now on at once.
    func releaseGrants() {
        let waiting = lock.withLock {
            defer { grantsHeld = false; grantWaiters = [] }
            return grantWaiters
        }
        for waiter in waiting { waiter.resume() }
    }
    /// How many push grants are held now.
    var heldGrants: Int { lock.withLock { grantWaiters.count } }

    /// Returns once a push grant may be sent.
    fileprivate func passGrantGate() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let held = lock.withLock {
                if grantsHeld { grantWaiters.append(waiter) }
                return grantsHeld
            }
            if !held { waiter.resume() }
        }
    }
    /// The hosting service no longer has any grant record, as after their
    /// 30 days: a removal that names one is refused `404 grant_not_found`.
    func forgetGrants() { lock.withLock { grants.removeAll() } }
    /// The newest grant of the task.
    func newestGrant(task: UUID) -> String? { lock.withLock { newestGrant[task.contractString] } }
    /// A removal is done at its `reads`-th read, not its second.
    func slowRemovals(reads: Int) { lock.withLock { removalReadsUntilDone = reads } }
    /// The text of every receipt the stand-in signed, in order.
    var receipts: [String] { lock.withLock { Array(receiptTexts.values) } }

    var requests: [Seen] { lock.withLock { seen } }
    /// Every request the stand-in account service saw.
    var accountRequests: [Seen] { lock.withLock { mintCalls } }
    /// Every hosting token the stand-in account service minted.
    var hostingTokens: Set<String> { lock.withLock { mintedTokens } }
    func app(task: UUID) -> HostedApp? { lock.withLock { apps[task.contractString] } }

    /// A client of this service with the given hosted session.
    func client(session: String? = StandInHostingService.session) -> HostingClient {
        _ = StubURLProtocol.session(host: accountsHost) { [self] request, body in mint(request, body) }
        let urlSession = StubURLProtocol.session(host: host) { [self] request, body in answer(request, body) }
        return HostingClient(
            baseURL: URL(string: "https://\(host)")!, session: { session }, urlSession: urlSession,
            accountsURL: URL(string: "https://\(accountsHost)")!)
    }

    /// `POST /hosting_tokens`: a hosting token for the stand-in session
    /// alone.
    private func mint(_ request: URLRequest, _ body: Data?) -> StubURLProtocol.Answer {
        lock.withLock {
            let authorization = request.value(forHTTPHeaderField: "Authorization")
            mintCalls.append(Seen(
                method: request.httpMethod ?? "GET", path: request.url?.path ?? "", authorization: authorization,
                body: nil))
            guard request.httpMethod == "POST", request.url?.path == "/hosting_tokens",
                  authorization == "Bearer \(Self.session)" else {
                return json(401, ["error": "A valid Leverage credential is required."])
            }
            let token = "lht2." + Self.id("standin", 20)
            mintedTokens.insert(token)
            return json(201, [
                "token": token, "audience": "leverage-hosting",
                "expires_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(900)),
            ])
        }
    }

    // MARK: - Answers

    private func json(_ status: Int, _ object: Any) -> StubURLProtocol.Answer {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return StubURLProtocol.Answer(status: status, body: data, headers: ["Content-Type": "application/json"])
    }

    /// The refusals answered so far, as "status code".
    private var refusals: [String] = []
    /// How many times the stand-in answered this refusal.
    func answers(status: Int, code: String) -> Int {
        lock.withLock { refusals.filter { $0 == "\(status) \(code)" }.count }
    }

    private func error(_ status: Int, _ code: String) -> StubURLProtocol.Answer {
        refusals.append("\(status) \(code)")
        return json(status, ["error": ["code": code, "message": "stand-in"]])
    }

    private func encoded<Value: Encodable>(_ value: Value) -> Any {
        let data = (try? JSONEncoder().encode(value)) ?? Data()
        return (try? JSONSerialization.jsonObject(with: data)) ?? [:]
    }

    private static func id(_ prefix: String, _ length: Int) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        return prefix + String((0..<length).map { _ in alphabet.randomElement()! })
    }

    private func pushedDigests() -> [String: String] {
        let file = dockerState.appendingPathComponent("docker-pushed.json")
        guard let data = FileManager.default.contents(atPath: file.path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return object
    }

    private func answer(_ request: URLRequest, _ body: Data?) -> StubURLProtocol.Answer {
        lock.withLock {
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? "GET"
            let decoded = body.flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: $0) }
            seen.append(Seen(
                method: method, path: path, authorization: request.value(forHTTPHeaderField: "Authorization"),
                body: decoded))
            guard let bearer = request.value(forHTTPHeaderField: "Authorization"), bearer.hasPrefix("Bearer "),
                  mintedTokens.contains(String(bearer.dropFirst("Bearer ".count))) else {
                return error(401, "session_invalid")
            }
            if unavailableAnswers > 0 {
                unavailableAnswers -= 1
                return error(503, "unavailable")
            }
            let parts = path.split(separator: "/").map(String.init)
            switch (method, parts) {
            case ("POST", ["v1", "push-grants"]): return pushGrant(decoded ?? [:])
            case ("POST", ["v1", "deploys"]): return startDeploy(decoded ?? [:])
            case ("GET", let p) where p.count == 3 && p[1] == "deploys": return readDeploy(p[2])
            case ("PUT", let p) where p.count == 7 && p[6] == "share": return share(p[4], decoded ?? [:])
            case ("PUT", let p) where p.count == 7 && p[6] == "name": return rename(p[4], decoded ?? [:])
            case ("POST", let p) where p.count == 7 && p[6] == "remove": return remove(p[4], decoded ?? [:])
            case ("GET", let p) where p.count == 6 && p[5] == "app":
                if let (status, code) = appReadRefusal { return error(status, code) }
                guard let app = apps[p[4]] else { return error(404, "not_found") }
                return json(200, ["app": encoded(app)])
            default: return error(404, "not_found")
            }
        }
    }

    private func string(_ body: [String: JSONValue], _ key: String) -> String? {
        if case .string(let value)? = body[key] { return value }
        return nil
    }

    private func pushGrant(_ body: [String: JSONValue]) -> StubURLProtocol.Answer {
        if let (status, code) = grantRefusal { return error(status, code) }
        guard let task = string(body, "task_id"), let asked = string(body, "image_digest"),
              let action = string(body, "action_id"), let workspace = string(body, "workspace_id"),
              case .object(let manifest)? = body["manifest"], case .string(let stack)? = manifest["stack"],
              body["catalog_entry"] != nil else { return error(400, "invalid_request") }
        if onlyAppShortName, case .object(let entry)? = body["catalog_entry"], case .string(let short)? = entry["short_name"],
           short != "app" {
            return error(400, "invalid_request")
        }
        let digest = grantDigest ?? asked
        if let bound = bindings[task] {
            if bound.action != action { return error(409, "binding_mismatch") }
            if bound.stack != stack { return error(409, "stack_changed") }
        }
        var newApp = false
        if apps[task] == nil {
            var prefix = "app"
            if case .object(let entry)? = body["catalog_entry"], case .string(let short)? = entry["short_name"] {
                prefix = short
            }
            let name = "\(prefix)-\(Self.id("", 4))"
            apps[task] = HostedApp(
                appID: Self.id("", 12), name: name, address: "https://\(name).apps.example", state: .reserved,
                shared: false, databaseFull: false)
            bindings[task] = (action, stack)
            newApp = true
        }
        guard let app = apps[task] else { return error(500, "internal") }
        if app.state == .removed { return error(409, "app_removed") }
        let grant = Self.id("grant_", 26)
        let repository = "\(Self.registry)/apps/\(app.appID)"
        grants[grant] = (task, digest, repository, action, workspace)
        newestGrant[task] = grant
        return json(201, [
            "grant_id": grant, "image_digest": digest, "workspace_id": workspace, "task_id": task,
            "action_id": action, "new_app": newApp, "app": encoded(app), "registry": Self.registry,
            "repository": repository,
            "credentials": ["username": "AWS", "password": Self.registryPassword],
            "issued_at": "2026-12-01T10:00:00.000Z", "expires_at": "2026-12-01T10:15:00.000Z",
        ])
    }

    private func steps(for task: String) -> [HostedDeploy.Step] {
        [.image, .database, .function, .migrate, .healthCheck, .switch, .cleanup, .receipt]
    }

    private func startDeploy(_ body: [String: JSONValue]) -> StubURLProtocol.Answer {
        guard let grantID = string(body, "grant_id"), let digest = string(body, "image_digest") else {
            return error(400, "invalid_request")
        }
        if let (status, code) = deployRefusal { return error(status, code) }
        guard let grant = grants[grantID] else { return error(404, "not_found") }
        if grantsExpired { return error(409, "grant_expired") }
        if newestGrant[grant.task] != grantID { return error(409, "grant_superseded") }
        if digest != grant.digest { return error(409, "digest_mismatch") }
        if let existing = deployByGrant[grantID] { return deployAnswer(200, existing) }
        let pushed = pushedDigests().contains { $0.key.hasPrefix(grant.repository + ":") && $0.value == "sha256:" + digest }
        guard pushed else { return error(409, "image_not_found") }
        let deployID = Self.id("deploy_", 26)
        deploys[deployID] = (grantID, steps(for: grant.task), 0)
        deployByGrant[grantID] = deployID
        return deployAnswer(202, deployID)
    }

    private func readDeploy(_ deployID: String) -> StubURLProtocol.Answer {
        guard let deploy = deploys[deployID] else { return error(404, "not_found") }
        deploys[deployID]?.done = min(deploy.done + 1, deploy.steps.count)
        return deployAnswer(200, deployID)
    }

    /// The deploy object, its receipt written in as the stand-in's own
    /// text: members out of order, spaces and an escaped slash, so that
    /// only the same bytes, not a decoded and encoded copy, match it.
    private func deployAnswer(_ status: Int, _ deployID: String) -> StubURLProtocol.Answer {
        var object = deployObject(deployID)
        guard let text = receiptTexts[deployID] else { return json(status, object) }
        object["receipt"] = "__STANDIN_RECEIPT__"
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        let written = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: #""__STANDIN_RECEIPT__""#, with: text)
        return StubURLProtocol.Answer(
            status: status, body: Data(written.utf8), headers: ["Content-Type": "application/json"])
    }

    // MARK: - Receipts

    /// The stand-in's receipt key: a made-up P-256 key for tests only.
    static let receiptKeyID = "standin-p256-1"

    #if canImport(CryptoKit)
    static let receiptKey = try! P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x2A, count: 32))
    #endif

    /// The receipt's signed bytes (hosting-api.md, "The receipt"): its
    /// members but `signature`, sorted, with no whitespace, as RFC 8785
    /// writes these all-ASCII strings.
    static func canonical(_ fields: [String: String]) -> Data {
        (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    /// A signed receipt's text, written the stand-in's own way.
    private func signReceipt(_ fields: [String: String]) -> String {
        var signature = "MEUCIQDstandin+signature/stand=="
        #if canImport(CryptoKit)
        if let signed = try? Self.receiptKey.signature(for: Self.canonical(fields)) {
            signature = signed.derRepresentation.base64EncodedString()
        }
        #endif
        func value(_ text: String) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: [text], options: [])) ?? Data()
            return String(decoding: data.dropFirst().dropLast(), as: UTF8.self)
        }
        // Not sorted, with spaces; JSONSerialization escapes the slashes.
        let order = ["signature", "address", "key_id", "grant_id", "image_digest", "action_id", "task_id",
                     "workspace_id", "signed_at"]
        let members = order.map { name in
            "\"\(name)\" : \(value(name == "signature" ? signature : fields[name] ?? ""))"
        }
        return "{ " + members.joined(separator: ", ") + " }"
    }

    private func deployObject(_ deployID: String) -> [String: Any] {
        let deploy = deploys[deployID]!
        let grant = grants[deploy.grant]!
        var state = "running"
        var step = deploy.steps[min(deploy.done, deploy.steps.count - 1)]
        var failure: Any = NSNull()
        var receipt: Any = NSNull()
        if let (failingStep, code) = deployFailure, let index = deploy.steps.firstIndex(of: failingStep),
           deploy.done > index {
            state = "failed"
            step = failingStep
            failure = ["code": code, "message": "stand-in failure"]
        } else if deploy.done >= deploy.steps.count {
            state = "succeeded"
            var app = apps[grant.task]!
            app = HostedApp(
                appID: app.appID, name: app.name, address: app.address, state: .live, shared: app.shared,
                databaseFull: false, liveImageDigest: grant.digest, deployedAt: "2026-12-01T10:05:40.125Z")
            apps[grant.task] = app
            liveGrant[grant.task] = deploy.grant
            if receiptTexts[deployID] == nil {
                receiptTexts[deployID] = signReceipt([
                    "key_id": Self.receiptKeyID, "grant_id": deploy.grant, "address": app.address,
                    "image_digest": grant.digest, "action_id": grant.action, "task_id": grant.task,
                    "workspace_id": grant.workspace, "signed_at": "2026-12-01T10:05:40.125Z",
                ])
            }
            receipt = "written by deployAnswer"
        }
        return [
            "deploy_id": deployID, "grant_id": deploy.grant, "image_digest": grant.digest, "state": state,
            "step": step.rawValue, "step_started_at": "2026-12-01T10:05:01.000Z",
            "started_at": "2026-12-01T10:05:00.000Z", "finished_at": NSNull(), "failure": failure,
            "receipt": receipt, "app": encoded(apps[grant.task]!),
        ]
    }

    private func share(_ task: String, _ body: [String: JSONValue]) -> StubURLProtocol.Answer {
        if let (status, code) = shareRefusal { return error(status, code) }
        guard let app = apps[task] else { return error(404, "not_found") }
        guard app.state == .live else { return error(409, "app_not_live") }
        guard case .bool(let shared)? = body["shared"] else { return error(400, "invalid_request") }
        let changed = HostedApp(
            appID: app.appID, name: app.name, address: app.address, state: app.state, shared: shared,
            databaseFull: app.databaseFull, liveImageDigest: app.liveImageDigest, deployedAt: app.deployedAt)
        if !sharesDropped { apps[task] = changed }
        return json(200, ["app": encoded(changed)])
    }

    /// hosting-api.md, Rename a task's app: the new name is the prefix, a
    /// hyphen and four characters; a sequence not greater than the last
    /// applied changes nothing, and answers the app as it is.
    private func rename(_ task: String, _ body: [String: JSONValue]) -> StubURLProtocol.Answer {
        if let (status, code) = renameRefusal { return error(status, code) }
        guard let app = apps[task] else { return error(404, "not_found") }
        guard app.state == .live else { return error(409, "app_not_live") }
        guard let prefix = string(body, "prefix"),
              prefix.range(of: "^[a-z0-9](?:[a-z0-9-]{0,40}[a-z0-9])?$", options: .regularExpression) != nil,
              !prefix.contains("--") else { return error(400, "invalid_name") }
        guard case .number(let raw)? = body["rename_sequence"] else { return error(400, "invalid_request") }
        let sequence = Int(raw)
        if let applied = renameApplied[task], sequence <= applied.sequence {
            if sequence == applied.sequence, applied.prefix != prefix { return error(409, "rename_mismatch") }
            return json(200, ["app": encoded(app)])
        }
        let name = "\(prefix)-\(Self.id("", 4))"
        let renamed = HostedApp(
            appID: app.appID, name: name, address: "https://\(name).apps.example", state: app.state,
            shared: app.shared, databaseFull: app.databaseFull, liveImageDigest: app.liveImageDigest,
            deployedAt: app.deployedAt)
        apps[task] = renamed
        renameApplied[task] = (sequence, prefix)
        return json(200, ["app": encoded(renamed)])
    }

    /// hosting-api.md, Remove app: a task with no app is `404 not_found`;
    /// a `grant_id` that names no grant of the task's app, which is there,
    /// is `404 grant_not_found` (`Hosting::ControlApi#remove`); one whose
    /// deploy is not the live version, while another is, takes down that
    /// deploy only and leaves the app live.
    private func remove(_ task: String, _ body: [String: JSONValue]) -> StubURLProtocol.Answer {
        guard let app = apps[task] else { return error(404, "not_found") }
        if let grant = string(body, "grant_id") {
            guard grants[grant]?.task == task else { return error(404, "grant_not_found") }
            if app.state == .live, liveGrant[task] != grant {
                return json(200, ["removal": ["state": "done", "scope": "deploy"], "app": encoded(app)])
            }
        }
        let reads = (removalReads[task] ?? 0) + 1
        removalReads[task] = reads
        let done = reads >= removalReadsUntilDone || app.state == .removed
        let left = HostedApp(
            appID: app.appID, name: app.name, address: app.address, state: done ? .removed : .removing,
            shared: false, databaseFull: false)
        apps[task] = left
        return json(done ? 200 : 202, [
            "removal": ["state": done ? "done" : "running", "scope": "app"], "app": encoded(left),
        ])
    }
}

/// The stand-in's client as a helper holds it, whose push grants a test can
/// hold open (`StandInHostingService.holdGrants`): a held grant waits here,
/// before it reaches the service, so its other calls go on meanwhile.
struct GatedHostingClient: HostingAPI {
    let service: StandInHostingService
    let base: HostingClient

    func requestPushGrant(_ body: PushGrantRequest) async throws -> PushGrant {
        await service.passGrantGate()
        return try await base.requestPushGrant(body)
    }

    func startDeploy(grantID: String, imageDigest: String) async throws -> HostedDeploy {
        try await base.startDeploy(grantID: grantID, imageDigest: imageDigest)
    }

    func readDeploy(_ deployID: String) async throws -> HostedDeploy { try await base.readDeploy(deployID) }

    func readApp(workspaceID: UUID, taskID: UUID) async throws -> HostedApp {
        try await base.readApp(workspaceID: workspaceID, taskID: taskID)
    }

    func setShare(workspaceID: UUID, taskID: UUID, actionID: UUID, shared: Bool, sequence: Int?) async throws
        -> HostedApp {
        try await base.setShare(
            workspaceID: workspaceID, taskID: taskID, actionID: actionID, shared: shared, sequence: sequence)
    }

    func removeApp(workspaceID: UUID, taskID: UUID, actionID: UUID, grantID: String?) async throws -> HostedRemoval {
        try await base.removeApp(workspaceID: workspaceID, taskID: taskID, actionID: actionID, grantID: grantID)
    }

    func renameApp(workspaceID: UUID, taskID: UUID, actionID: UUID, prefix: String, sequence: Int) async throws
        -> HostedApp {
        try await base.renameApp(
            workspaceID: workspaceID, taskID: taskID, actionID: actionID, prefix: prefix, sequence: sequence)
    }
}
