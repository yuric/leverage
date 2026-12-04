import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LeverageKit
import LeverageTestSupport
import Testing

// The Live app card's revision (FR-176, FR-181, FR-187): `LiveApp.revision`
// is read from the task page, and every card command sends it back as
// `live_app_revision`, only when the card gave one.

@Suite("Live app revision")
struct LiveAppRevisionTests {
    private static let action = UUID(uuidString: "00000000-0000-4000-8000-0000000000AA")!
    private static let task = UUID(uuidString: "00000000-0000-4000-8000-0000000000A1")!

    private func json(_ value: some Encodable) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: LeverageJSON.encoder().encode(value))
    }

    @Test("LiveApp reads revision from the contract's example, and an older server's read as none")
    func liveAppRevision() throws {
        let example = try #require(ContractDocument.examples(of: "LiveApp").first)
        let live = try LeverageJSON.decoder().decode(LiveApp.self, from: ContractDocument.data(example))
        #expect(live.revision == 42)
        let older = """
            {"action_id": "00000000-0000-4000-8000-000000000301", "workspace_id": "00000000-0000-4000-8000-000000000303",
             "step": "live", "helper_step": null, "cause": null, "address": null, "shared": false}
            """
        #expect(try LeverageJSON.decoder().decode(LiveApp.self, from: Data(older.utf8)).revision == nil)
        let written = try LeverageJSON.encoder().encode(LiveApp(
            actionID: UUID(), workspaceID: UUID(), step: .live, revision: 7))
        #expect(try LeverageJSON.decoder().decode(LiveApp.self, from: written).revision == 7)
    }

    @Test("the card commands' bodies carry live_app_revision only when given, and fit their schemas")
    func requestBodies() throws {
        #expect(try json(SetAppShareRequest(shared: true)) == .object(["shared": .bool(true)]))
        #expect(try json(SetAppShareRequest(shared: true, liveAppRevision: 7))
            == .object(["shared": .bool(true), "live_app_revision": .number(7)]))
        let criterion = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        #expect(try json(ReturnForReworkRequest(criterionIDs: [criterion]))
            == .object(["criterion_ids": .array([.string(criterion.contractString)])]))
        #expect(try json(ReturnForReworkRequest(criterionIDs: [criterion], liveAppRevision: 7))
            == .object(["criterion_ids": .array([.string(criterion.contractString)]), "live_app_revision": .number(7)]))
        #expect(try json(LiveAppCommandRequest(liveAppRevision: 7)) == .object(["live_app_revision": .number(7)]))
        #expect(try json(LiveAppCommandRequest(liveAppRevision: nil)) == .object([:]))
        for (name, body) in [
            ("SetAppShareRequest", try json(SetAppShareRequest(shared: false, liveAppRevision: 7))),
            ("ReturnForReworkRequest", try json(ReturnForReworkRequest(criterionIDs: [criterion], liveAppRevision: 7))),
            ("BoundChoiceRequest", try json(LiveAppCommandRequest(liveAppRevision: 7))),
        ] {
            let properties = try #require(ContractDocument.schema(name)?["properties"]?.objectValue, "\(name)")
            for key in body.objectValue?.keys ?? [:].keys { #expect(properties[key] != nil, "\(name).\(key)") }
        }
    }

    /// Calls each unbound card command with a revision, on the HTTP client
    /// and on the fake, and returns what each sent.
    @Test("the client sends live_app_revision in the body of each unbound card command, and the fake records the same")
    func clientSendsRevision() async throws {
        typealias Call = @Sendable (any OwnerAPI, IdempotencyKey) async throws -> PlainOutcome
        let calls: [(ContractOperation, String, JSONValue, Call)] = [
            (.waiveAction, Self.action.contractString, .object(["live_app_revision": .number(7)]),
             { try await $0.waiveAction(actionID: Self.action, liveAppRevision: 7, key: $1) }),
            (.retrySnapshot, Self.task.contractString, .object(["live_app_revision": .number(7)]),
             { try await $0.retrySnapshot(taskID: Self.task, liveAppRevision: 7, key: $1) }),
            (.retryBuild, Self.action.contractString, .object(["live_app_revision": .number(7)]),
             { try await $0.retryBuild(actionID: Self.action, liveAppRevision: 7, key: $1) }),
            (.retryDeploy, Self.action.contractString, .object(["live_app_revision": .number(7)]),
             { try await $0.retryDeploy(actionID: Self.action, liveAppRevision: 7, key: $1) }),
            (.removeApp, Self.action.contractString, .object(["live_app_revision": .number(7)]),
             { try await $0.removeApp(actionID: Self.action, liveAppRevision: 7, key: $1) }),
            (.setAppShare, Self.action.contractString, .object(["shared": .bool(true), "live_app_revision": .number(7)]),
             { try await $0.setAppShare(actionID: Self.action, shared: true, liveAppRevision: 7, key: $1) }),
        ]
        for (operation, id, body, call) in calls {
            let host = "live-app-revision-\(operation.rawValue.replacingOccurrences(of: "_", with: "-")).test"
            let key = IdempotencyKey()
            let session = StubURLProtocol.session(host: host, answer: .init(status: 200, json: """
                {"key":"\(key.value)","command":"\(operation.rawValue)","outcome":"completed","result":null,"refusal":null}
                """))
            let client = OwnerClient(baseURL: URL(string: "http://\(host)")!, sessionToken: "lvo_x", session: session)
            _ = try await call(client, key)
            let sent = try #require(StubURLProtocol.requests(host: host).first, "\(operation)")
            #expect(sent.url?.path.contains(id) == true, "\(operation)")
            let data = try #require(sent.body, "\(operation) sent no body")
            #expect(try JSONDecoder().decode(JSONValue.self, from: data) == body, "\(operation)")
            #expect(sent.header("Content-Type") == "application/json", "\(operation)")

            let fake = FakeOwnerAPI()
            let command = try #require(CommandName(rawValue: operation.rawValue))
            fake.script {
                let ok: @Sendable (UUID, IdempotencyKey) async throws -> PlainOutcome = { _, key in
                    .completed(nil, key: key.value, command: command)
                }
                $0.waiveAction = ok
                $0.retrySnapshot = ok
                $0.retryBuild = ok
                $0.retryDeploy = ok
                $0.removeApp = ok
                $0.setAppShare = { _, _, key in .completed(nil, key: key.value, command: command) }
            }
            _ = try await call(fake, key)
            #expect(fake.calls.last?.body == body, "\(operation)")
        }
    }

    @Test("without a revision the unbound commands send no body, as before")
    func clientWithoutRevision() async throws {
        let host = "live-app-revision-none.test"
        let key = IdempotencyKey()
        let session = StubURLProtocol.session(host: host, answer: .init(status: 200, json: """
            {"key":"\(key.value)","command":"remove_app","outcome":"completed","result":null,"refusal":null}
            """))
        let client = OwnerClient(baseURL: URL(string: "http://\(host)")!, sessionToken: "lvo_x", session: session)
        _ = try await client.removeApp(actionID: Self.action, liveAppRevision: nil, key: key)
        let sent = try #require(StubURLProtocol.requests(host: host).first)
        #expect(sent.body == nil || sent.body?.isEmpty == true)
    }
}
