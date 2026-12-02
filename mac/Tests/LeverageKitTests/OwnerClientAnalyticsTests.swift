import Foundation
import LeverageTestSupport
import Testing
@testable import LeverageKit

/// `get_analytics` from the owner client: the figures and the tasks behind
/// one figure (FR-155, FR-168, FR-169), each decoded from the contract's own
/// example. The operation answers with Analytics or with its task list.
@Suite("OwnerClient Analytics")
struct OwnerClientAnalyticsTests {
    private static let token = "lvo_made-up-analytics-token"
    private static let project = UUID(uuidString: "00000000-0000-4000-8000-0000000000E1")!

    private func client(_ host: String, answer component: String) throws -> OwnerClient {
        let example = try #require(ContractDocument.examples(of: component).first)
        return OwnerClient(
            baseURL: try #require(URL(string: "http://\(host):3000")), sessionToken: Self.token,
            session: StubURLProtocol.session(
                host: host, answer: .init(status: 200, body: try ContractDocument.data(example))))
    }

    private func query(_ request: StubURLProtocol.Recorded) -> [String: String] {
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    @Test("the figures are read with the period and the Mac's time zone, and All projects sends no project")
    func readsFigures() async throws {
        let host = "analytics-all.test"
        let figures = try await client(host, answer: "Analytics")
            .analytics(period: .last7Days, timeZone: "America/Los_Angeles", project: .all)

        let sent = try #require(StubURLProtocol.requests(host: host).first)
        #expect(sent.method == "GET")
        #expect(sent.url?.path == "/v1/owner/analytics")
        #expect(sent.header("Authorization") == "Bearer \(Self.token)")
        #expect(sent.header("Idempotency-Key") == nil)
        #expect(query(sent) == ["period": "last_7_days", "time_zone": "America/Los_Angeles"])

        #expect(figures.meta.period == .last7Days)
        #expect(figures.meta.bucket == .day)
        #expect(figures.meta.projectScope == .all)
        #expect(figures.throughput.added.fromGallery == 1)
        #expect(figures.throughput.timeToDone.medianSeconds == 600)
        #expect(figures.time.byKind.first?.stepKind == .build)
        #expect(figures.waiting.owner.first?.reason == .ownerQuestion)
        #expect(figures.waiting.review.first?.rule == nil)
        #expect(figures.criteria.topCriteria.first?.text == "The made-up page opens.")
        #expect(figures.reviews.doneAtFirstReview.of == 3)
        #expect(figures.ruleChecks.rules.first?.results.first?.result == .passed)
        #expect(figures.interruptions.recovery.ceilingSeconds == nil)
        #expect(figures.interruptions.handoffs.first?.to.source == .removedCredential)
        #expect(figures.spend.spend == Decimal(string: "0.42"))
        #expect(figures.spend.notRecordedBefore == LeverageJSON.date(from: "2026-11-26T09:12:00Z"))
        #expect(figures.spend.budgets.first?.budget == 50)
        #expect(!figures.agents.seats.isEmpty)
    }

    @Test("No project sends none, and one project sends its id in lower case",
          arguments: [AnalyticsProjectFilter.none, .project(project)])
    func projectFilter(_ project: AnalyticsProjectFilter) async throws {
        let host = project == .none ? "analytics-none.test" : "analytics-one.test"
        _ = try await client(host, answer: "Analytics")
            .analytics(period: .allTime, timeZone: "Europe/Lisbon", project: project)
        let sent = try #require(StubURLProtocol.requests(host: host).first)
        let expected = project == .none ? "none" : Self.project.uuidString.lowercased()
        #expect(query(sent) == ["period": "all_time", "time_zone": "Europe/Lisbon", "project_id": expected])
    }

    @Test("a time zone with a plus sign arrives whole, not as a space")
    func plusInTimeZone() async throws {
        let host = "analytics-plus.test"
        _ = try await client(host, answer: "Analytics")
            .analytics(period: .today, timeZone: "Etc/GMT+5", project: .all)
        let sent = try #require(StubURLProtocol.requests(host: host).first)
        let raw = try #require(sent.url?.absoluteString)
        #expect(raw.contains("time_zone=Etc/GMT%2B5"), "\(raw)")
        #expect(query(sent)["time_zone"] == "Etc/GMT+5")
    }

    @Test("the tasks behind a figure are read with the figure and its value, under the same filter")
    func readsTaskList() async throws {
        let host = "analytics-tasks.test"
        let list = try await client(host, answer: "AnalyticsTaskList").analyticsTasks(
            figure: .doneInRounds, value: "2", period: .last30Days, timeZone: "America/Los_Angeles",
            project: .project(Self.project))

        let sent = try #require(StubURLProtocol.requests(host: host).first)
        #expect(sent.method == "GET")
        #expect(sent.url?.path == "/v1/owner/analytics")
        #expect(query(sent) == [
            "period": "last_30_days", "time_zone": "America/Los_Angeles",
            "project_id": Self.project.uuidString.lowercased(), "figure": "done_in_rounds", "value": "2",
        ])
        let example = try #require(ContractDocument.examples(of: "AnalyticsTaskList").first)
        #expect(list.total == example["total"]?.numberValue.map { Int($0) })
        #expect(list.tasks.count == example["tasks"]?.arrayValue?.count)
    }

    @Test("a figure without a value sends no value")
    func taskListWithoutValue() async throws {
        let host = "analytics-tasks-plain.test"
        _ = try await client(host, answer: "AnalyticsTaskList").analyticsTasks(
            figure: .overCap, value: nil, period: .allTime, timeZone: "UTC", project: .all)
        let sent = try #require(StubURLProtocol.requests(host: host).first)
        #expect(query(sent) == ["period": "all_time", "time_zone": "UTC", "figure": "over_cap"])
    }

    @Test("every example of both answers decodes")
    func examplesDecode() throws {
        for component in ["Analytics", "AnalyticsTaskList"] {
            let examples = ContractDocument.examples(of: component)
            #expect(!examples.isEmpty, "\(component)")
            for example in examples {
                let data = try ContractDocument.data(example)
                if component == "Analytics" {
                    _ = try LeverageJSON.decoder().decode(Analytics.self, from: data)
                } else {
                    _ = try LeverageJSON.decoder().decode(AnalyticsTaskList.self, from: data)
                }
            }
        }
    }

    @Test("a work kind this build does not know decodes as other work, and the known ones round-trip")
    func unknownWork() throws {
        let json = Data("""
            [{"work":"future_work","tokens":2,"spend":0},
             {"work":"propose_solutions","tokens":5,"spend":0.1},
             {"work":"replying","tokens":1,"spend":0}]
            """.utf8)
        let rows = try LeverageJSON.decoder().decode([AnalyticsWorkSpend].self, from: json)
        #expect(rows.map(\.work) == [.other("future_work"), .proposeSolutions, .replying])
        #expect(rows.first?.work.rawValue == "future_work")
        for work in AnalyticsWork.known {
            #expect(AnalyticsWork(rawValue: work.rawValue) == work)
        }
        let listed = ContractDocument.schema("AnalyticsWorkSpend")?["properties"]?["work"]?["enum"]?.arrayValue?
            .compactMap(\.stringValue)
        #expect(AnalyticsWork.known.map(\.rawValue) == listed)
    }

    @Test("the owner fake records the query the client sends and answers what was scripted")
    func fakeRecordsQuery() async throws {
        let fake = FakeOwnerAPI()
        await #expect(throws: FakeAPIError.notScripted(.getAnalytics)) {
            _ = try await fake.analytics(period: .today, timeZone: "UTC", project: .all)
        }
        let example = try #require(ContractDocument.examples(of: "AnalyticsTaskList").first)
        let list = try LeverageJSON.decoder().decode(AnalyticsTaskList.self, from: ContractDocument.data(example))
        fake.script { $0.analyticsTasks = { _, _, _, _, _ in list } }
        _ = try await fake.analyticsTasks(
            figure: .stepKind, value: "wait_owner", period: .last90Days, timeZone: "UTC", project: .none)
        #expect(fake.calls.map(\.query) == [
            ["period": "today", "time_zone": "UTC"],
            ["period": "last_90_days", "time_zone": "UTC", "project_id": "none", "figure": "step_kind",
             "value": "wait_owner"],
        ])
    }
}
