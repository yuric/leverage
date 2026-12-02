import Foundation
import LeverageTestSupport
import Testing
@testable import LeverageKit

struct InboxSolutionTests {
    @Test func ownerReadPreservesTheRevisionAndTheValuesBehindEachNumber() throws {
        let item = """
            {"id":"11111111-1111-4111-8111-111111111111","kind":"task_budget_reached",
             "about_kind":"task","about_id":"22222222-2222-4222-8222-222222222222",
             "choices":["raise_cap","other"],"facts":{},"state":"open",
             "opened_at":"2026-12-01T12:00:00Z","opened_seq":7,"revision":4,
             "solutions":[{"choice":"raise_cap","text":"Raise the cap to $12.","shown_values":{"budget_cap":12},
               "recommended":true,"reason":"The agent needs another hour."},
               {"choice":"other","text":"Other","shown_values":{},"recommended":false,"reason":null}],
             "needed":"Choose a cap.","project_name":"Invoices","agent_name":"Builder","notes":[]}
            """
        let decoded = try LeverageJSON.decoder().decode(InboxItem.self, from: Data(item.utf8))
        let encoded = try LeverageJSON.encoder().encode(decoded)
        let wire = try JSONDecoder().decode([String: JSONValue].self, from: encoded)
        #expect(wire["revision"] == .number(4))
        #expect(wire["solutions"]?[0]?["shown_values"]?["budget_cap"] == .number(12))
        #expect(wire["agent_name"] == .string("Builder"))
    }
}

extension InboxSolutionTests {
    @Test func boundCommandGoesToTheChoiceEndpointWithOneKeyAndOriginalValues() async throws {
        let host = "bound-response.test"
        let key = IdempotencyKey()
        let session = StubURLProtocol.session(host: host, answer: .init(status: 200, body: Data("""
            {"key":"\(key.value)","command":"save_access_response","outcome":"completed","result":{},"refusal":null}
            """.utf8)))
        defer { session.invalidateAndCancel() }
        let client = OwnerClient(baseURL: URL(string: "http://\(host)")!, sessionToken: "test-session", session: session)
        let item = UUID(), task = UUID(), request = UUID()
        let fields: [String: JSONValue] = ["text": .string("Please wait"), "settles": .bool(false)]
        let bound = SolutionBinding(itemID: item, revision: 7, choice: .other, shownValues: fields)
        _ = try await client.submitSolution(
            InboxSolutionCommand(.saveAccessResponse, id: task, requestID: request,
                                 fields: ["text": .string("Please wait")], binding: bound), key: key).completedResult()
        let requests = StubURLProtocol.requests(host: host)
        try #require(requests.count == 1)
        #expect(requests[0].url?.path == "/v1/owner/tasks/\(task.contractString)/access/\(request.contractString)/response")
        #expect(requests[0].header("Idempotency-Key") == key.value)
        let data = try #require(requests[0].body)
        let wire = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(wire["text"] == .string("Please wait"))
        #expect(wire["binding"] == .object(["item_id": .string(item.contractString), "revision": .number(7),
                                            "choice": .string("other"), "shown_values": .object(fields)]))
    }
}

extension InboxSolutionTests {
    @Test func navigatingAnOptionChecksItsRevisionAndUsesTheReturnedDestination() async throws {
        let host = "inbox-navigation.test"
        let item = UUID(), task = UUID()
        let session = StubURLProtocol.session(host: host, answer: .init(status: 200, body: Data("""
            {"screen":"task","task_id":"\(task.contractString)"}
            """.utf8)))
        defer { session.invalidateAndCancel() }
        let client = OwnerClient(baseURL: URL(string: "http://\(host)")!, sessionToken: "sample", session: session)
        let binding = SolutionBinding(itemID: item, revision: 6, choice: .openTask, shownValues: [:])
        let destination = try await client.inboxNavigation(binding)
        #expect(destination == InboxNavigation(screen: .task, taskID: task))
        let request = try #require(StubURLProtocol.requests(host: host).first)
        #expect(request.method == "GET")
        #expect(request.url?.path == "/v1/owner/inbox/\(item.contractString)/navigation")
        #expect(request.url?.query == "revision=6&choice=open_task")
        #expect(request.body == nil)
    }
}
