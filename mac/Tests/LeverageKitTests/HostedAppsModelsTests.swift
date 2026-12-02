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

    @Test("each call carries the hosted session as its bearer and the spec's path and body")
    func bearerPathAndBody() async throws {
        let host = "hosting-\(UUID().uuidString.lowercased()).example"
        let session = StubURLProtocol.session(host: host, answer: .init(status: 200, json: #"{"app": \#(Self.appJSON)}"#))
        let client = HostingClient(baseURL: URL(string: "https://\(host)")!, session: { "madeUpSession" }, urlSession: session)
        let app = try await client.setShare(workspaceID: workspace, taskID: task, actionID: action, shared: true)
        #expect(app.shared && app.state == .live && app.name == "pocket-to-do-7k2q")
        let seen = try #require(StubURLProtocol.requests(host: host).last)
        #expect(seen.method == "PUT")
        #expect(seen.url?.path == "/v1/workspaces/\(workspace.contractString)/tasks/\(task.contractString)/app/share")
        #expect(seen.header("Authorization") == "Bearer madeUpSession")
        let body = try JSONDecoder().decode(JSONValue.self, from: try #require(seen.body))
        #expect(body == .object(["action_id": .string(action.contractString), "shared": .bool(true)]))
    }

    @Test("an error answer is read as its code and status; 429 and 5xx are worth retrying")
    func errors() async throws {
        let host = "hosting-\(UUID().uuidString.lowercased()).example"
        let session = StubURLProtocol.session(host: host, answers: [
            .init(status: 409, json: #"{"error": {"code": "app_not_live", "message": "x"}}"#),
            .init(status: 503, json: #"{"error": {"code": "unavailable", "message": "x"}}"#),
        ])
        let client = HostingClient(baseURL: URL(string: "https://\(host)")!, session: { "s" }, urlSession: session)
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

    @Test("with no hosted session nothing is sent")
    func noSession() async throws {
        let host = "hosting-\(UUID().uuidString.lowercased()).example"
        let session = StubURLProtocol.session(host: host, answer: .init(status: 200, json: "{}"))
        let client = HostingClient(baseURL: URL(string: "https://\(host)")!, session: { nil }, urlSession: session)
        await #expect(throws: HostingError.notSignedIn) {
            try await client.readApp(workspaceID: workspace, taskID: task)
        }
        #expect(StubURLProtocol.requests(host: host).isEmpty)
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
