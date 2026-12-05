import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

#if canImport(CryptoKit)
import CryptoKit
#endif

// The Kit's half of Hosted apps (FR-173 to FR-188): the helper request's
// new params, the helper's command bodies against the contract's examples,
// the hosting service's client and its failure mapping, and SHA-256.

@Suite("Hosted apps models")
struct HostedAppsModelsTests {
    @Test("a deploy request's params carry its task, action, workspace, digest and catalog entry")
    func deployParams() throws {
        let json = """
            {"action_id": "00000000-0000-4000-8000-000000000301",
             "task_id": "00000000-0000-4000-8000-000000000302",
             "workspace_id": "00000000-0000-4000-8000-000000000303",
             "image_digest": "\(String(repeating: "a", count: 64))",
             "catalog_entry": {"id": "pocket-to-do", "version": 2, "short_name": "pocket-to-do"}}
            """
        let params = try LeverageJSON.decoder().decode(HelperRequestParams.self, from: Data(json.utf8))
        #expect(params.actionID?.contractString == "00000000-0000-4000-8000-000000000301")
        #expect(params.taskID?.contractString == "00000000-0000-4000-8000-000000000302")
        #expect(params.workspaceID?.contractString == "00000000-0000-4000-8000-000000000303")
        #expect(params.imageDigest == String(repeating: "a", count: 64))
        #expect(params.catalogEntry == HostedCatalogEntry(id: "pocket-to-do", version: 2, shortName: "pocket-to-do"))
    }

    @Test("a null or absent catalog entry, share and snapshot hash read as nil, and set ones as given")
    func optionalParams() throws {
        let empty = try LeverageJSON.decoder().decode(
            HelperRequestParams.self, from: Data(#"{"catalog_entry": null, "task_id": null}"#.utf8))
        #expect(empty.catalogEntry == nil && empty.taskID == nil && empty.shared == nil && empty.snapshotHash == nil)
        let share = try LeverageJSON.decoder().decode(
            HelperRequestParams.self,
            from: Data(#"{"shared": true, "snapshot_hash": "\#(String(repeating: "b", count: 64))"}"#.utf8))
        #expect(share.shared == true)
        #expect(share.snapshotHash == String(repeating: "b", count: 64))
        let written = try JSONDecoder().decode(JSONValue.self, from: LeverageJSON.encoder().encode(share))
        #expect(Set(written.objectValue?.keys.map { $0 } ?? []) == ["shared", "snapshot_hash"])
    }

    /// Each command body decodes the contract's example and writes exactly
    /// its fields back.
    private func roundTrip<Model: Codable & Equatable & SendableMetatype>(_ component: String, _ type: Model.Type)
        throws {
        let examples = ContractDocument.examples(of: component)
        #expect(!examples.isEmpty, "\(component) has examples")
        for example in examples {
            let model = try LeverageJSON.decoder().decode(Model.self, from: ContractDocument.data(example))
            let written = try JSONDecoder().decode(JSONValue.self, from: LeverageJSON.encoder().encode(model))
            #expect(written == example, "\(component)")
        }
    }

    @Test("the helper's command bodies match the contract's examples, field for field")
    func commandBodies() throws {
        try roundTrip("RecordWorkSnapshotRequest", RecordWorkSnapshotRequest.self)
        try roundTrip("ReportSnapshotFailedRequest", ReportSnapshotFailedRequest.self)
        try roundTrip("RecordImageDigestRequest", RecordImageDigestRequest.self)
        try roundTrip("ReportBuildUnavailableRequest", ReportBuildUnavailableRequest.self)
        try roundTrip("StartDeployRequest", StartDeployRequest.self)
        try roundTrip("StopDeployRequest", StopDeployRequest.self)
        try roundTrip("RecordDeployReceiptRequest", RecordDeployReceiptRequest.self)
        try roundTrip("ReportDeployFailedRequest", ReportDeployFailedRequest.self)
        try roundTrip("DeployReceipt", DeployReceipt.self)
        try roundTrip("HostedRequestProgress", HostedRequestProgress.self)
    }

    @Test("the Live app card's facts read the contract's example and write it back")
    func liveAppExample() throws {
        try roundTrip("LiveApp", LiveApp.self)
        let example = try #require(ContractDocument.examples(of: "LiveApp").first)
        let live = try LeverageJSON.decoder().decode(LiveApp.self, from: ContractDocument.data(example))
        #expect(live.step == .live && live.address == "https://pocket-to-do-7k2q.apps.example" && !live.shared)
        #expect(live.workspaceID.contractString == "00000000-0000-4000-8000-000000000303")
        #expect(live.pending == .shareOn && !live.shareOffered && !live.removeOffered)
    }

    @Test("share_offered and remove_offered read as the server says, and as false from an older server")
    func liveAppOffered() throws {
        let head = """
            {"action_id": "00000000-0000-4000-8000-000000000301", "workspace_id": "00000000-0000-4000-8000-000000000303",
             "step": "live", "helper_step": null, "cause": null, "address": "https://a.apps.example", "shared": false,
             "pending": null
            """
        func read(_ tail: String) throws -> LiveApp {
            try LeverageJSON.decoder().decode(LiveApp.self, from: Data((head + tail + "}").utf8))
        }
        for (share, remove) in [(false, false), (true, false), (false, true), (true, true)] {
            let live = try read(", \"share_offered\": \(share), \"remove_offered\": \(remove)")
            #expect(live.shareOffered == share && live.removeOffered == remove)
        }
        let older = try read("")
        #expect(!older.shareOffered && !older.removeOffered)
        let lost = try read(", \"share_unconfirmed\": true, \"make_private_offered\": true")
        #expect(lost.shareUnconfirmed && lost.makePrivateOffered)
        #expect(!older.shareUnconfirmed && !older.makePrivateOffered)
        let kept = try LeverageJSON.decoder().decode(LiveApp.self, from: LeverageJSON.encoder().encode(lost))
        #expect(kept.shareUnconfirmed && kept.makePrivateOffered)
        let written = try LeverageJSON.encoder().encode(LiveApp(
            actionID: UUID(), workspaceID: UUID(), step: .live, shareOffered: true, removeOffered: true))
        let back = try LeverageJSON.decoder().decode(LiveApp.self, from: written)
        #expect(back.shareOffered && back.removeOffered)
    }

    @Test("every step the contract lists reads as its case; an unknown step or helper step does not break the read")
    func liveAppSteps() throws {
        let steps = try #require(ContractDocument.schema("LiveApp")?["properties"]?["step"]?["enum"]?.arrayValue)
            .compactMap(\.stringValue)
        for step in steps {
            let read = LiveApp.Step(rawValue: step)
            if case .unknown = read { Issue.record("\(step) is not known") }
            #expect(read.rawValue == step)
        }
        let json = """
            {"action_id": "00000000-0000-4000-8000-000000000301", "workspace_id": "00000000-0000-4000-8000-000000000303",
             "step": "teleporting", "helper_step": "levitate", "cause": "a_new_cause", "address": null, "shared": false}
            """
        let live = try LeverageJSON.decoder().decode(LiveApp.self, from: Data(json.utf8))
        #expect(live.step == .unknown("teleporting") && live.helperStep == nil && live.cause == "a_new_cause")
    }

    @Test("every step a hosted request may report, Share's and Remove app's included, is a case (FR-187)")
    func hostedProgressSteps() throws {
        let steps = try #require(ContractDocument.schema("HostedRequestProgress")?["properties"]?["step"]?["enum"]?
            .arrayValue).compactMap(\.stringValue)
        #expect(steps.contains("share") && steps.contains("remove"))
        for step in steps { #expect(HostedRequestProgress.Step(rawValue: step)?.rawValue == step, "\(step)") }
    }

    /// What `GET /v1/owner/helper-requests/{id}` and `GET /v1/helper/next`
    /// answer for a hosted request once the helper reported a step: the
    /// progress entry is a `HostedRequestProgress`, not a check.
    @Test("a hosted request's status with a reported step decodes, and its step reads back (RequestProgress)")
    func hostedRequestStatusWithStep() throws {
        func status(_ kind: String, _ progress: String) -> Data {
            Data("""
                {"as_of_seq": 42, "request": {"id": "00000000-0000-4000-8000-000000000401", "kind": "\(kind)",
                 "seat_id": null, "credential_id": null, "state": "picked_up",
                 "requested_at": "2026-12-03T10:00:00.000000Z", "picked_up_at": "2026-12-03T10:00:01.000000Z",
                 "finished_at": null, "result": null,
                 "params": {"task_id": "00000000-0000-4000-8000-000000000302",
                            "action_id": "00000000-0000-4000-8000-000000000301",
                            "workspace_id": "00000000-0000-4000-8000-000000000303", "scope": "app", "grant_id": null},
                 "progress": \(progress), "updated_at": "2026-12-03T10:00:31.000000Z"}}
                """.utf8)
        }
        let decoder = LeverageJSON.decoder()
        for (kind, step) in [("remove_app", "remove"), ("set_share", "share"), ("deploy_app", "upload")] {
            let read = try decoder.decode(HelperRequestStatus.self, from: status(kind, #"[{"step": "\#(step)"}]"#))
            #expect(read.request.step?.rawValue == step)
            #expect(read.request.progress.isEmpty)
            let again = try decoder.decode(HelperRequest.self, from: LeverageJSON.encoder().encode(read.request))
            #expect(again == read.request)
        }
        let checks = try decoder.decode(HelperRequestStatus.self, from: status(
            "verify", #"[{"check": "tool_installed", "state": "passed", "failure": null, "install": null}]"#))
        #expect(checks.request.progress.map(\.check) == [.toolInstalled])
        #expect(checks.request.step == nil)
        #expect(throws: DecodingError.self) {
            try decoder.decode(HelperRequestStatus.self, from: status("remove_app", #"[{"step": "repaint"}]"#))
        }
    }

    @Test("pending reads each change the contract lists; null, missing or unknown reads nil (FR-187)")
    func liveAppPending() throws {
        let listed = try #require(ContractDocument.schema("LiveApp")?["properties"]?["pending"]?["enum"]?.arrayValue)
            .compactMap(\.stringValue)
        #expect(Set(listed) == Set(LiveApp.Pending.allCases.map(\.rawValue)))
        let head = """
            {"action_id": "00000000-0000-4000-8000-000000000301", "workspace_id": "00000000-0000-4000-8000-000000000303",
             "step": "live", "helper_step": null, "cause": null, "address": "https://a.apps.example", "shared": true
            """
        func read(_ tail: String) throws -> LiveApp {
            try LeverageJSON.decoder().decode(LiveApp.self, from: Data((head + tail + "}").utf8))
        }
        for pending in LiveApp.Pending.allCases {
            #expect(try read(#", "pending": "\#(pending.rawValue)""#).pending == pending)
        }
        #expect(try read(#", "pending": null"#).pending == nil)
        #expect(try read("").pending == nil)
        #expect(try read(#", "pending": "repaint""#).pending == nil)
        let written = try LeverageJSON.encoder().encode(LiveApp(
            actionID: UUID(), workspaceID: UUID(), step: .live, address: "https://a.apps.example", pending: .shareOff))
        #expect(try LeverageJSON.decoder().decode(LiveApp.self, from: written).pending == .shareOff)
    }

    @Test("a task page without live_app, or with null, reads no live app")
    func taskPageWithoutLiveApp() throws {
        let example = try #require(ContractDocument.examples(of: "TaskPage").first)
        guard case .object(var object) = example else { Issue.record("not an object"); return }
        object["live_app"] = nil
        let page = try LeverageJSON.decoder().decode(TaskPage.self, from: ContractDocument.data(.object(object)))
        #expect(page.liveApp == nil)
        object["live_app"] = .null
        #expect(try LeverageJSON.decoder().decode(TaskPage.self, from: ContractDocument.data(.object(object))).liveApp == nil)
    }

    @Test("a remove_app request's params carry its scope and, for a waived deploy, the grant")
    func removeParams() throws {
        let json = #"{"scope": "deploy", "grant_id": "grant_abcdefghijklmnopqrstuvwxyz"}"#
        let params = try LeverageJSON.decoder().decode(HelperRequestParams.self, from: Data(json.utf8))
        #expect(params.scope == .deploy && params.grantID == "grant_abcdefghijklmnopqrstuvwxyz")
        let whole = try LeverageJSON.decoder().decode(
            HelperRequestParams.self, from: Data(#"{"scope": "app", "grant_id": null}"#.utf8))
        #expect(whole.scope == .app && whole.grantID == nil)
    }

    @Test("a set_share request's params carry its change sequence, or none (FR-187)")
    func shareParams() throws {
        let json = #"""
            {"task_id": "00000000-0000-4000-8000-000000000001", "action_id": "00000000-0000-4000-8000-000000000002",
             "workspace_id": "00000000-0000-4000-8000-000000000003", "shared": true,
             "share_sequence": 9007199254740991}
            """#
        let params = try LeverageJSON.decoder().decode(HelperRequestParams.self, from: Data(json.utf8))
        #expect(params.shared == true && params.shareSequence == 9_007_199_254_740_991)
        let earlier = try LeverageJSON.decoder().decode(HelperRequestParams.self, from: Data(#"{"shared": false}"#.utf8))
        #expect(earlier.shared == false && earlier.shareSequence == nil)
        let null = try LeverageJSON.decoder().decode(
            HelperRequestParams.self, from: Data(#"{"shared": false, "share_sequence": null}"#.utf8))
        #expect(null.shareSequence == nil)
    }

    @Test("a receipt goes back byte for byte as the hosting service wrote its fields")
    func receiptVerbatim() throws {
        let text = #"{"action_id":"00000000-0000-4000-8000-000000000301","address":"https://pocket-to-do-7k2q.apps.example","grant_id":"grant_abcdefghijklmnopqrstuvwxyz","image_digest":"5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e","key_id":"hosting-p256-1","signature":"MEUCIQ+/x==","signed_at":"2026-12-01T10:05:40.125Z","task_id":"00000000-0000-4000-8000-000000000302","workspace_id":"00000000-0000-4000-8000-000000000303"}"#
        let receipt = try LeverageJSON.decoder().decode(DeployReceipt.self, from: Data(text.utf8))
        #expect(String(decoding: try LeverageJSON.encoder().encode(receipt), as: UTF8.self) == text)
    }

    @Test("every deploy failure code maps to the cause hosting-api.md's table gives")
    func failureMapping() {
        let table: [(String, DeployFailureCause?)] = [
            ("image_not_found", .pushFailed), ("image_invalid", .pushFailed),
            ("database_failed", .hostingUnreachable), ("function_failed", .hostingUnreachable),
            ("migration_failed", .healthCheckFailed), ("health_check_failed", .healthCheckFailed),
            ("superseded", nil), ("account_locked", .hostingUnreachable), ("account_deleted", .hostingUnreachable),
            ("app_removed", .hostingUnreachable), ("internal", .hostingUnreachable),
            ("a_code_not_known_yet", .hostingUnreachable),
        ]
        for (code, cause) in table {
            #expect(HostedDeploy.failureCause(forCode: code) == cause, "\(code)")
        }
    }

    @Test("SHA-256 gives the standard's test vectors, portably and with CryptoKit alike")
    func sha256Vectors() {
        let vectors = [
            ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            ("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            ("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
             "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
        ]
        for (text, hex) in vectors {
            var portable = PortableSHA256()
            portable.update(data: Data(text.utf8))
            #expect(portable.finalizeHex() == hex)
            #expect(SHA256Hasher.hex(Data(text.utf8)) == hex)
        }
        // Many small updates give what one large one does.
        let bytes = Data((0..<10_000).map { UInt8($0 % 251) })
        var pieces = PortableSHA256()
        var index = 0
        while index < bytes.count {
            let end = min(index + 37, bytes.count)
            pieces.update(data: bytes[index..<end])
            index = end
        }
        #expect(pieces.finalizeHex() == SHA256Hasher.hex(bytes))
    }
}

@Suite("Hosting client")
struct HostingClientTests {
    private let workspace = UUID(uuidString: "00000000-0000-4000-8000-000000000303")!
    private let task = UUID(uuidString: "00000000-0000-4000-8000-000000000302")!
    private let action = UUID(uuidString: "00000000-0000-4000-8000-000000000301")!

    private static let appJSON = """
        {"app_id": "k7q2m4x9a3bd", "name": "pocket-to-do-7k2q", "address": "https://pocket-to-do-7k2q.apps.example",
         "workspace_id": "00000000-0000-4000-8000-000000000303", "task_id": "00000000-0000-4000-8000-000000000302",
         "action_id": "00000000-0000-4000-8000-000000000301", "stack": "web_app", "state": "live", "shared": true,
         "database_full": false, "live_image_digest": null, "deployed_at": null}
        """

    /// The account service's `POST /hosting_tokens` on a host of its own:
    /// it numbers the tokens it mints (`lht2.minted1`, …), each valid for
    /// `lifetime` seconds.
    private final class Accounts: @unchecked Sendable {
        let host = "accounts-\(UUID().uuidString.lowercased()).example"
        let lifetime: TimeInterval
        private let lock = NSLock()
        private var minted = 0
        init(lifetime: TimeInterval = 900) { self.lifetime = lifetime }
        var mints: Int { lock.withLock { minted } }
        var url: URL { URL(string: "https://\(host)")! }
        func install(replying override: StubURLProtocol.Answer? = nil) {
            _ = StubURLProtocol.session(host: host) { [self] _, _ in
                if let override { return override }
                let n = lock.withLock { () -> Int in
                    minted += 1
                    return minted
                }
                let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(lifetime))
                return .init(status: 201, json: #"{"token": "lht2.minted\#(n)", "audience": "leverage-hosting", "expires_at": "\#(expires)"}"#)
            }
        }
    }

    private final class SessionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String
        init(_ value: String) { stored = value }
        var value: String {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    private func makeClient(
        _ accounts: Accounts, hosting host: String, session: @escaping @Sendable () -> String?,
        hostingAnswers: [StubURLProtocol.Answer], accountsAnswer: StubURLProtocol.Answer? = nil
    ) -> HostingClient {
        accounts.install(replying: accountsAnswer)
        let urlSession = StubURLProtocol.session(host: host, answers: hostingAnswers)
        return HostingClient(
            baseURL: URL(string: "https://\(host)")!, session: session, urlSession: urlSession,
            accountsURL: accounts.url)
    }

    private func newHost() -> String { "hosting-\(UUID().uuidString.lowercased()).example" }

    private func appAnswer() -> StubURLProtocol.Answer { .init(status: 200, json: #"{"app": \#(Self.appJSON)}"#) }

    @Test("a call mints a hosting token with the session at the account service and sends only that token to the hosting service")
    func bearerPathAndBody() async throws {
        let host = newHost()
        let accounts = Accounts()
        let client = makeClient(accounts, hosting: host, session: { "madeUpSession" }, hostingAnswers: [appAnswer()])
        let app = try await client.setShare(
            workspaceID: workspace, taskID: task, actionID: action, shared: true, sequence: nil)
        #expect(app.shared && app.state == .live && app.name == "pocket-to-do-7k2q")
        let minting = try #require(StubURLProtocol.requests(host: accounts.host).last)
        #expect(minting.method == "POST" && minting.url?.path == "/hosting_tokens")
        #expect(minting.header("Authorization") == "Bearer madeUpSession")
        #expect(minting.body == Data("{}".utf8))
        let seen = try #require(StubURLProtocol.requests(host: host).last)
        #expect(seen.method == "PUT")
        #expect(seen.url?.path == "/v1/workspaces/\(workspace.contractString)/tasks/\(task.contractString)/app/share")
        #expect(seen.header("Authorization") == "Bearer lht2.minted1")
        for request in StubURLProtocol.requests(host: host) {
            let headers = (request.request.allHTTPHeaderFields ?? [:]).values.joined()
            #expect(!headers.contains("madeUpSession"))
            #expect(!String(decoding: request.body ?? Data(), as: UTF8.self).contains("madeUpSession"))
        }
        let body = try JSONDecoder().decode(JSONValue.self, from: try #require(seen.body))
        #expect(body == .object(["action_id": .string(action.contractString), "shared": .bool(true)]))
    }

    @Test("a Share's change sequence is sent as a whole number (FR-187)")
    func shareSequenceInBody() async throws {
        let host = newHost()
        let client = makeClient(Accounts(), hosting: host, session: { "madeUpSession" }, hostingAnswers: [appAnswer()])
        _ = try await client.setShare(
            workspaceID: workspace, taskID: task, actionID: action, shared: false, sequence: 1_764_000_000_000_001)
        let seen = try #require(StubURLProtocol.requests(host: host).last)
        let text = String(decoding: try #require(seen.body), as: UTF8.self)
        #expect(text.contains(#""share_sequence":1764000000000001"#))
    }

    @Test("two calls reuse one minted token")
    func tokenIsReused() async throws {
        let host = newHost()
        let accounts = Accounts()
        let client = makeClient(accounts, hosting: host, session: { "s1" }, hostingAnswers: [appAnswer()])
        _ = try await client.readApp(workspaceID: workspace, taskID: task)
        _ = try await client.readApp(workspaceID: workspace, taskID: task)
        #expect(accounts.mints == 1)
        #expect(StubURLProtocol.requests(host: host).map { $0.header("Authorization") }
            == ["Bearer lht2.minted1", "Bearer lht2.minted1"])
    }

    @Test("a token within 60 seconds of its expiry is minted anew")
    func tokenNearExpiryIsReminted() async throws {
        let host = newHost()
        let accounts = Accounts(lifetime: 30)
        let client = makeClient(accounts, hosting: host, session: { "s1" }, hostingAnswers: [appAnswer()])
        _ = try await client.readApp(workspaceID: workspace, taskID: task)
        _ = try await client.readApp(workspaceID: workspace, taskID: task)
        #expect(accounts.mints == 2)
        #expect(StubURLProtocol.requests(host: host).map { $0.header("Authorization") }
            == ["Bearer lht2.minted1", "Bearer lht2.minted2"])
    }

    @Test("a changed session mints anew")
    func changedSessionMintsAnew() async throws {
        let host = newHost()
        let accounts = Accounts()
        let current = SessionBox("first")
        let client = makeClient(accounts, hosting: host, session: { current.value }, hostingAnswers: [appAnswer()])
        _ = try await client.readApp(workspaceID: workspace, taskID: task)
        current.value = "second"
        _ = try await client.readApp(workspaceID: workspace, taskID: task)
        #expect(accounts.mints == 2)
        #expect(StubURLProtocol.requests(host: accounts.host).map { $0.header("Authorization") }
            == ["Bearer first", "Bearer second"])
    }

    @Test("a hosting 401 session_invalid mints once more and retries once; a second 401 surfaces")
    func sessionInvalidRetriesOnce() async throws {
        let host = newHost()
        let accounts = Accounts()
        let invalid = StubURLProtocol.Answer(status: 401, json: #"{"error": {"code": "session_invalid", "message": "x"}}"#)
        let client = makeClient(accounts, hosting: host, session: { "s1" }, hostingAnswers: [invalid, appAnswer()])
        _ = try await client.readApp(workspaceID: workspace, taskID: task)
        #expect(accounts.mints == 2)
        #expect(StubURLProtocol.requests(host: host).map { $0.header("Authorization") }
            == ["Bearer lht2.minted1", "Bearer lht2.minted2"])

        let otherHost = newHost()
        let always = makeClient(Accounts(), hosting: otherHost, session: { "s1" }, hostingAnswers: [invalid])
        await #expect(throws: HostingError.refused(status: 401, code: "session_invalid")) {
            try await always.readApp(workspaceID: workspace, taskID: task)
        }
        #expect(StubURLProtocol.requests(host: otherHost).count == 2)
    }

    @Test("an account service 401 is refused session_invalid and nothing reaches the hosting service")
    func accountServiceRefuses() async throws {
        let host = newHost()
        let client = makeClient(
            Accounts(), hosting: host, session: { "s1" }, hostingAnswers: [appAnswer()],
            accountsAnswer: .init(status: 401, json: #"{"error": "A valid Leverage credential is required."}"#))
        await #expect(throws: HostingError.refused(status: 401, code: "session_invalid")) {
            try await client.readApp(workspaceID: workspace, taskID: task)
        }
        #expect(StubURLProtocol.requests(host: host).isEmpty)
    }

    @Test("an unavailable account service is worth retrying; an unreadable answer is unreachable")
    func accountServiceUnavailable() async throws {
        let host = newHost()
        let down = makeClient(
            Accounts(), hosting: host, session: { "s1" }, hostingAnswers: [appAnswer()],
            accountsAnswer: .init(status: 503, json: "{}"))
        do {
            _ = try await down.readApp(workspaceID: workspace, taskID: task)
            Issue.record("a 503 answered")
        } catch let error as HostingError {
            #expect(error == .refused(status: 503, code: "account_service_unavailable") && error.isWorthRetrying)
        }
        let garbled = makeClient(
            Accounts(), hosting: host, session: { "s1" }, hostingAnswers: [appAnswer()],
            accountsAnswer: .init(status: 201, json: "nonsense"))
        await #expect(throws: HostingError.unreachable) {
            try await garbled.readApp(workspaceID: workspace, taskID: task)
        }
        #expect(StubURLProtocol.requests(host: host).isEmpty)
    }

    @Test("a minted token with a bad shape, audience, expiry or the session itself is refused and nothing reaches the hosting service")
    func badMintAnswers() async throws {
        let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(900))
        let tooLong = "lht2." + String(repeating: "a", count: HostingClient.maxTokenLength - 4)
        let answers: [String] = [
            #"{"token": "lht2.ok", "audience": "other", "expires_at": "\#(expires)"}"#,
            #"{"token": "", "audience": "leverage-hosting", "expires_at": "\#(expires)"}"#,
            #"{"token": "lht2.has space", "audience": "leverage-hosting", "expires_at": "\#(expires)"}"#,
            #"{"token": "\#(tooLong)", "audience": "leverage-hosting", "expires_at": "\#(expires)"}"#,
            #"{"token": "lht2.session", "audience": "leverage-hosting", "expires_at": "\#(expires)"}"#,
            #"{"token": "lht2.ok", "audience": "leverage-hosting", "expires_at": "tomorrow"}"#,
        ]
        for json in answers {
            let host = newHost()
            let client = makeClient(
                Accounts(), hosting: host, session: { "lht2.session" }, hostingAnswers: [appAnswer()],
                accountsAnswer: .init(status: 201, json: json))
            await #expect(throws: HostingError.unreachable) {
                try await client.readApp(workspaceID: workspace, taskID: task)
            }
            #expect(StubURLProtocol.requests(host: host).isEmpty)
        }
    }

    /// base64url without padding, as the account service writes each part
    /// of a hosting token.
    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// A hosting token shaped as the account service mints it
    /// (accounts/app/models/hosting_token.rb): "lht2.", the base64url JSON
    /// payload, ".", and a base64url DER ECDSA P-256 signature, here 72
    /// made-up bytes, the longest such a signature runs. The key ID is the
    /// longest the service allows.
    private static func accountServiceToken() -> String {
        let kid = String(repeating: "k", count: 32)
        let payload = #"{"aud":"leverage-hosting","kid":"\#(kid)","sid":9007199254740991,"sub":"3f6c2a1e-8b4d-4c7a-9e21-5d0b7a6c4f18","exp":1796119200}"#
        let signature = Data([0x30, 0x46, 0x02, 0x21] + Array(repeating: UInt8(0xA7), count: 68))
        return "lht2." + base64URL(Data(payload.utf8)) + "." + base64URL(signature)
    }

    @Test("a minted token is opaque: the account service's lht2 shape, an unknown prefix and one of exactly the cap are all sent as minted")
    func opaqueMintedTokens() async throws {
        let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(900))
        let realistic = Self.accountServiceToken()
        #expect(realistic.hasPrefix("lht2.") && realistic.utf8.count > 200)
        #expect(realistic.utf8.count <= HostingClient.maxTokenLength)
        let atCap = "lht2." + String(repeating: "b", count: HostingClient.maxTokenLength - 5)
        for token in [realistic, "lht9.someFutureShape", "opaque-token_without.a.known.prefix", atCap] {
            let host = newHost()
            let client = makeClient(
                Accounts(), hosting: host, session: { "madeUpSession" }, hostingAnswers: [appAnswer()],
                accountsAnswer: .init(
                    status: 201,
                    json: #"{"token": "\#(token)", "audience": "leverage-hosting", "expires_at": "\#(expires)"}"#))
            let app = try await client.readApp(workspaceID: workspace, taskID: task)
            #expect(app.name == "pocket-to-do-7k2q")
            let seen = try #require(StubURLProtocol.requests(host: host).last)
            #expect(seen.header("Authorization") == "Bearer \(token)")
        }
    }

    @Test("an error answer is read as its code and status; 429 and 5xx are worth retrying")
    func errors() async throws {
        let host = newHost()
        let client = makeClient(Accounts(), hosting: host, session: { "s" }, hostingAnswers: [
            .init(status: 409, json: #"{"error": {"code": "app_not_live", "message": "x"}}"#),
            .init(status: 503, json: #"{"error": {"code": "unavailable", "message": "x"}}"#),
        ])
        await #expect(throws: HostingError.refused(status: 409, code: "app_not_live")) {
            try await client.readApp(workspaceID: workspace, taskID: task)
        }
        do {
            _ = try await client.readApp(workspaceID: workspace, taskID: task)
            Issue.record("a 503 answered")
        } catch let error as HostingError {
            #expect(error == .refused(status: 503, code: "unavailable") && error.isWorthRetrying)
        }
        #expect(!HostingError.refused(status: 409, code: "x").isWorthRetrying)
        #expect(HostingError.refused(status: 429, code: "rate_limited").isWorthRetrying)
    }

    @Test("with no hosted session nothing is sent to either service")
    func noSession() async throws {
        let host = newHost()
        let accounts = Accounts()
        let client = makeClient(accounts, hosting: host, session: { nil }, hostingAnswers: [.init(status: 200, json: "{}")])
        await #expect(throws: HostingError.notSignedIn) {
            try await client.readApp(workspaceID: workspace, taskID: task)
        }
        #expect(StubURLProtocol.requests(host: host).isEmpty)
        #expect(StubURLProtocol.requests(host: accounts.host).isEmpty)
    }

    @Test("a push grant's request writes a null catalog entry and a static site's manifest without its web fields")
    func pushGrantBody() throws {
        let request = PushGrantRequest(
            workspaceID: workspace, taskID: task, actionID: action, imageDigest: String(repeating: "c", count: 64),
            catalogEntry: nil, manifest: HostedManifest(stack: .staticSite))
        let body = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(request))
        #expect(body.objectValue?["catalog_entry"] == .null)
        #expect(body.objectValue?["manifest"] == .object(["stack": .string("static_site")]))
        #expect(String(describing: RegistryCredentials(username: "AWS", password: "secretValue")).contains("secretValue") == false)
    }
}
