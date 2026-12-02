import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@Suite("OwnerClient agent floor")
struct OwnerClientAgentFloorTests {
    @Test("the read sends the owner's midnight instant and decodes working and waiting facts")
    func readsFloor() async throws {
        let host = "agents-floor.test"
        let answer = StubURLProtocol.Answer(status: 200, json: """
            {
              "cards":[{
                "seat":{"id":"00000000-0000-4000-8000-000000000001","name":"Builder",
                        "provider":"claude","role":"builder","enabled":true,"paused":false,"wanted_running":false,
                        "permissions":{"work":true,"deliver":true,"create":true},"present":true},
                "state":"waiting_on_you","since":"2026-12-01T08:15:00Z",
                "work":{"kind":"task","task":{"id":"00000000-0000-4000-8000-000000000002",
                        "title":"Ship the report","project_id":null,"project_name":null},
                        "started_at":"2026-12-01T08:00:00Z","criterion":"Check totals",
                        "passed":2,"total":3,"spent":1.426},
                "next_build_task":null,"open_mention_attempt_id":null,"reply_started_at":null,
                "waiting_for_credential_id":null,"credential_name":null,"reset_at":null,
                "wait_reason":"owner_hold","oldest_item":null,"more_items":0
              }],
              "disabled_seats":[{"id":"00000000-0000-4000-8000-000000000003","name":"Off"}],
              "counts":[{"state":"waiting_on_you","count":1}],"reported_spend":14.62,"done":6,
              "as_of":"2026-12-01T09:00:00Z"
            }
            """)
        let since = try #require(ISO8601DateFormatter().date(from: "2026-12-01T07:00:00Z"))
        let client = OwnerClient(
            baseURL: try #require(URL(string: "http://\(host):3000")),
            sessionToken: "lvo_made-up-floor-token",
            session: StubURLProtocol.session(host: host, answers: [answer]))

        let floor = try await client.agentFloor(since: since)
        let card = try #require(floor.cards.first)
        #expect(card.state == .waitingOnYou)
        #expect(card.waitReason == "owner_hold")
        guard case .task(let task, let startedAt, let criterion, let passed, let total, let spent) = card.work else {
            Issue.record("Expected the task work fields")
            return
        }
        #expect(task.title == "Ship the report")
        #expect(startedAt == since.addingTimeInterval(3_600))
        #expect(criterion == "Check totals")
        #expect(passed == 2 && total == 3 && spent == 1.426)
        #expect(floor.disabledSeats.map(\.name) == ["Off"])
        #expect(floor.counts.first?.state == .waitingOnYou)
        #expect(floor.counts.first?.count == 1)
        #expect(floor.reportedSpend == 14.62 && floor.done == 6)
        #expect(floor.asOf == since.addingTimeInterval(7_200))

        let request = try #require(StubURLProtocol.requests(host: host).first)
        let url = try #require(request.url)
        #expect(request.method == "GET")
        #expect(url.path == "/v1/owner/floor")
        #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [
            URLQueryItem(name: "since", value: LeverageJSON.string(from: since))
        ])
        #expect(request.header("Authorization") == "Bearer lvo_made-up-floor-token")
        #expect(request.header("Idempotency-Key") == nil)
    }
}
